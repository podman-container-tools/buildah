package control

import (
	"context"
	"errors"
	"fmt"
	"slices"
	"time"

	controlapi "github.com/moby/buildkit/api/services/control"
	digest "github.com/opencontainers/go-digest"
	"go.podman.io/common/libimage"
	"go.podman.io/storage"
	"google.golang.org/grpc/codes"
	"google.golang.org/grpc/status"
	"google.golang.org/protobuf/types/known/timestamppb"
)

// mirrors github.com/moby/buildkit/client.UsageRecordTypeRegular
const recordTypeRegular = "regular"

type controlServer struct {
	controlapi.UnimplementedControlServer
	store   storage.Store
	runtime *libimage.Runtime
}

// NewServer returns a ControlServer backed by store
func NewServer(store storage.Store, opts *libimage.RuntimeOptions) (controlapi.ControlServer, error) {
	runtime, err := libimage.RuntimeFromStore(store, opts)
	if err != nil {
		return nil, err
	}
	return &controlServer{store: store, runtime: runtime}, nil
}

// grpcError converts err to a gRPC status error. An error that already carries
// a status, such as a failed Send, keeps it, context errors map to Canceled or
// DeadlineExceeded, and anything else is Internal
func grpcError(err error) error {
	if err == nil {
		return nil
	}
	if s, ok := status.FromError(err); ok {
		return s.Err()
	}
	if s := status.FromContextError(err); s.Code() != codes.Unknown {
		return s.Err()
	}
	return status.Error(codes.Internal, err.Error())
}

// DiskUsage reports one record per image except manifest lists. An image is
// in use if a container or manifest list depends on it, and shared if a tagged
// image depends on it. Records that are neither are what Prune removes
func (c *controlServer) DiskUsage(ctx context.Context, req *controlapi.DiskUsageRequest) (*controlapi.DiskUsageResponse, error) {
	if req == nil {
		return nil, status.Error(codes.InvalidArgument, "nil request")
	}
	if len(req.GetFilter()) != 0 || req.GetAgeLimit() != 0 {
		return nil, status.Error(codes.Unimplemented, "filters and age limits are not supported")
	}
	records, err := c.usageRecords(ctx)
	if err != nil {
		return nil, grpcError(err)
	}
	return &controlapi.DiskUsageResponse{Record: records}, nil
}

func (c *controlServer) usageRecords(ctx context.Context) ([]*controlapi.UsageRecord, error) {
	images, err := c.runtime.ListImages(ctx, &libimage.ListImagesOptions{SetListData: true})
	if err != nil {
		return nil, err
	}

	// One pass over storage containers, which covers buildah working containers
	containers, err := c.store.Containers()
	if err != nil {
		return nil, err
	}
	hasContainer := make(map[string]bool, len(containers))
	for _, ctr := range containers {
		hasContainer[ctr.ImageID] = true
	}

	// Big data (config, manifest, signatures) counts toward an image's size,
	// as it does in what Prune reports as freed
	storeImages, err := c.store.Images()
	if err != nil {
		return nil, err
	}
	bigData := make(map[string]int64, len(storeImages))
	for _, img := range storeImages {
		for _, size := range img.BigDataSizes {
			bigData[img.ID] += size
		}
	}

	parentOf := make(map[string]string, len(images))
	for _, img := range images {
		if p := img.ListData.Parent; p != nil {
			parentOf[img.ID()] = p.ID()
		}
	}

	// Manifest lists and the instances they reference
	isList := make(map[string]bool)
	inManifestList := make(map[digest.Digest]bool)
	for _, img := range images {
		if img.TopLayer() != "" {
			continue // manifest lists have no layers
		}
		list, err := img.ToManifestList()
		if err != nil {
			if errors.Is(err, libimage.ErrNotAManifestList) || errors.Is(err, storage.ErrImageUnknown) {
				continue
			}
			return nil, err
		}
		data, err := list.Inspect()
		if err != nil {
			return nil, err
		}
		isList[img.ID()] = true
		for _, m := range data.Manifests {
			inManifestList[m.Digest] = true
		}
	}

	// Containers and manifest lists mark an image and its parents in use,
	// tags mark them shared
	inUse := make(map[string]bool, len(images))
	shared := make(map[string]bool, len(images))
	mark := func(m map[string]bool, id string) {
		for ; id != "" && !m[id]; id = parentOf[id] {
			m[id] = true
		}
	}
	for _, img := range images {
		referenced := slices.ContainsFunc(img.Digests(), func(d digest.Digest) bool {
			return inManifestList[d]
		})
		if hasContainer[img.ID()] || referenced {
			mark(inUse, img.ID())
		}
		if len(img.Names()) != 0 {
			mark(shared, img.ID())
		}
	}

	var records []*controlapi.UsageRecord
	for _, img := range images {
		if err := ctx.Err(); err != nil {
			return nil, err
		}
		id := img.ID()
		if isList[id] {
			continue
		}
		size, err := c.ownSize(img, img.ListData.Parent)
		if err != nil {
			if errors.Is(err, storage.ErrLayerUnknown) {
				continue // removed since ListImages
			}
			return nil, fmt.Errorf("computing size of image %s: %w", id, err)
		}
		size += bigData[id]
		rec := &controlapi.UsageRecord{
			ID:         id,
			CreatedAt:  timestamppb.New(img.Created()),
			RecordType: recordTypeRegular,
			InUse:      inUse[id],
			Shared:     shared[id],
			Size:       size,
			// Not tracked by buildah: LastUsedAt, UsageCount, Description
		}
		if p := parentOf[id]; p != "" {
			rec.Parents = []string{p}
		}
		records = append(records, rec)
	}
	return records, nil
}

// ownSize returns the uncompressed size of the layer img adds on top of its
// parent, or 0 if it adds none, measured like libimage's space limits. The
// caller adds the image's big data
func (c *controlServer) ownSize(img, parent *libimage.Image) (int64, error) {
	top := img.TopLayer()
	if top == "" || (parent != nil && parent.TopLayer() == top) {
		return 0, nil
	}
	layer, err := c.store.Layer(top)
	if err != nil {
		return -1, err
	}
	if layer.UncompressedSize != -1 {
		return layer.UncompressedSize, nil
	}
	return c.store.DiffSize("", top)
}

// Prune removes untagged images that no container uses and no manifest list
// references, along with their dangling parents, and streams a record for
// each removed image. KeepDuration and the space limits are handed to
// libimage, which removes the oldest candidates first. Buildah doesn't track
// last use, so both go by creation time. Tagged images are never removed,
// so All has no additional effect
func (c *controlServer) Prune(req *controlapi.PruneRequest, stream controlapi.Control_PruneServer) error {
	if req == nil {
		return status.Error(codes.InvalidArgument, "nil request")
	}
	if len(req.GetFilter()) != 0 {
		return status.Error(codes.Unimplemented, "filters are not supported")
	}
	if req.GetKeepDuration() < 0 || req.GetReservedSpace() < 0 || req.GetMaxUsedSpace() < 0 || req.GetMinFreeSpace() < 0 {
		return status.Error(codes.InvalidArgument, "keep duration and space limits must not be negative")
	}

	filters := []string{"dangling=true", "containers=false"}
	if d := req.GetKeepDuration(); d > 0 {
		// storage doesn't track last use, so this is measured from creation
		filters = append(filters, "until="+time.Duration(d).String())
	}

	reports, rmErrs := c.runtime.RemoveImages(stream.Context(), nil, &libimage.RemoveImagesOptions{
		Filters:       filters,
		WithSize:      true,
		ReservedSpace: req.GetReservedSpace(),
		MaxUsedSpace:  req.GetMaxUsedSpace(),
		MinFreeSpace:  req.GetMinFreeSpace(),
	})

	// A dangling parent or a candidate can pick up a container after it was
	// selected, skip those rather than failing the prune
	errs := slices.DeleteFunc(rmErrs, func(err error) bool {
		return errors.Is(err, storage.ErrImageUsedByContainer)
	})

	// Report everything that was removed even if some removals failed, and
	// stop reporting after a send failure
	var sendErr error
	for _, r := range reports {
		if !r.Removed || sendErr != nil {
			continue
		}
		sendErr = stream.Send(&controlapi.UsageRecord{
			ID:         r.ID,
			Size:       r.FreedSize,
			RecordType: recordTypeRegular,
		})
	}
	return grpcError(errors.Join(append(errs, sendErr)...))
}
