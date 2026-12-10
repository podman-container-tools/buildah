package control

import (
	"context"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"slices"
	"sync/atomic"
	"testing"
	"time"

	controlapi "github.com/moby/buildkit/api/services/control"
	rspec "github.com/opencontainers/runtime-spec/specs-go"
	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"
	"go.podman.io/buildah"
	"go.podman.io/common/libimage"
	imageStorage "go.podman.io/image/v5/storage"
	"go.podman.io/image/v5/types"
	"go.podman.io/storage"
	storageTypes "go.podman.io/storage/types"
	"google.golang.org/grpc"
	"google.golang.org/grpc/codes"
	"google.golang.org/grpc/status"
)

// These tests can't be parallelized: they use buildah.NewBuilder(), which
// touches a global in go-selinux (see containers/buildah#5967)

var testSystemContext = types.SystemContext{
	SignaturePolicyPath:      "../../../tests/policy.json",
	SystemRegistriesConfPath: "../../../tests/registries.conf",
}

// imageCounter keeps image names and layer contents unique, so storage never
// reuses a layer between two test images
var imageCounter atomic.Int64

func TestMain(m *testing.M) {
	if buildah.InitReexec() {
		return
	}
	os.Exit(m.Run())
}

// faultyStore injects errors into the store calls DiskUsage and Prune make
type faultyStore struct {
	storage.Store
	containersErr error
	layerErr      map[string]error // keyed by layer ID
	onLayer       func()
	deleteImage   func(id string) error // runs before the real delete; an error is returned instead
}

func (s *faultyStore) Containers() ([]storage.Container, error) {
	if s.containersErr != nil {
		return nil, s.containersErr
	}
	return s.Store.Containers()
}

func (s *faultyStore) Layer(id string) (*storage.Layer, error) {
	if s.onLayer != nil {
		s.onLayer()
	}
	if err, ok := s.layerErr[id]; ok {
		return nil, err
	}
	return s.Store.Layer(id)
}

// libimage removes with DeleteImageWithSize when WithSize is set
func (s *faultyStore) DeleteImageWithSize(id string, commit bool) ([]string, int64, error) {
	if s.deleteImage != nil {
		if err := s.deleteImage(id); err != nil {
			return nil, 0, err
		}
	}
	return s.Store.DeleteImageWithSize(id, commit)
}

func newTestStore(t *testing.T) storage.Store {
	t.Helper()
	driver := os.Getenv("STORAGE_DRIVER")
	if driver == "" {
		driver = "vfs"
	}
	store, err := storage.GetStore(storageTypes.StoreOptions{
		RunRoot:         t.TempDir(),
		GraphRoot:       t.TempDir(),
		GraphDriverName: driver,
	})
	require.NoError(t, err)
	t.Cleanup(func() {
		if _, err := store.Shutdown(true); err != nil {
			t.Logf("shutting down temporary store: %v", err)
		}
	})
	return store
}

func newTestServer(t *testing.T, store storage.Store) *controlServer {
	t.Helper()
	srv, err := NewServer(store, &libimage.RuntimeOptions{SystemContext: &testSystemContext})
	require.NoError(t, err)
	return srv.(*controlServer)
}

// commitImage builds a tagged image on top of from ("scratch" for none) and
// returns its ID. With emptyLayer set, the commit only changes config, so the
// image should reuse its parent's top layer
func commitImage(t *testing.T, store storage.Store, from string, emptyLayer bool) string {
	t.Helper()
	ctx := t.Context()
	n := imageCounter.Add(1)

	b, err := buildah.NewBuilder(ctx, store, buildah.BuilderOptions{
		FromImage:     from,
		SystemContext: &testSystemContext,
		NamespaceOptions: []buildah.NamespaceOption{{
			Name: string(rspec.NetworkNamespace),
			Host: true,
		}},
	})
	require.NoError(t, err)
	// NewBuilder leaves a working container behind, which would make the
	// image look in use
	defer func() { assert.NoError(t, b.Delete()) }()

	if emptyLayer {
		b.SetEnv("STEP", fmt.Sprint(n))
	} else {
		file := filepath.Join(t.TempDir(), fmt.Sprintf("file%d", n))
		require.NoError(t, os.WriteFile(file, fmt.Appendf(nil, "layer %d", n), 0o644))
		require.NoError(t, b.AddContext(ctx, "/", false, buildah.AddAndCopyOptions{}, file))
	}
	b.SetCreatedBy(fmt.Sprintf("step %d", n))

	ref, err := imageStorage.Transport.ParseStoreReference(store, fmt.Sprintf("localhost/control-test:%d", n))
	require.NoError(t, err)
	id, _, _, err := b.Commit(ctx, ref, buildah.CommitOptions{
		SystemContext: &testSystemContext,
		EmptyLayer:    emptyLayer,
	})
	require.NoError(t, err)
	return id
}

// chain builds n tagged images, each on top of the previous one, and returns
// their IDs base first
func chain(t *testing.T, store storage.Store, n int) []string {
	t.Helper()
	ids := make([]string, 0, n)
	from := "scratch"
	for range n {
		id := commitImage(t, store, from, false)
		ids = append(ids, id)
		from = id
	}
	return ids
}

// independent builds n untagged images on scratch, oldest first
func independent(t *testing.T, store storage.Store, n int) []string {
	t.Helper()
	ids := make([]string, 0, n)
	for range n {
		ids = append(ids, commitImage(t, store, "scratch", false))
	}
	untag(t, store, ids...)
	return ids
}

func untag(t *testing.T, store storage.Store, ids ...string) {
	t.Helper()
	for _, id := range ids {
		img, err := store.Image(id)
		require.NoError(t, err)
		require.NoError(t, store.RemoveNames(id, img.Names))
	}
}

func topLayer(t *testing.T, store storage.Store, id string) string {
	t.Helper()
	img, err := store.Image(id)
	require.NoError(t, err)
	return img.TopLayer
}

func bigDataSize(t *testing.T, store storage.Store, id string) int64 {
	t.Helper()
	img, err := store.Image(id)
	require.NoError(t, err)
	var size int64
	for _, s := range img.BigDataSizes {
		size += s
	}
	return size
}

// prunableSize is what libimage counts for removing an image that shares no
// layers: its top layer's uncompressed size plus its big data
func prunableSize(t *testing.T, store storage.Store, id string) int64 {
	t.Helper()
	layer, err := store.Layer(topLayer(t, store, id))
	require.NoError(t, err)
	size := layer.UncompressedSize
	if size == -1 {
		size, err = store.DiffSize("", layer.ID)
		require.NoError(t, err)
	}
	return size + bigDataSize(t, store, id)
}

func addToManifestList(t *testing.T, srv *controlServer, id string) {
	t.Helper()
	list, err := srv.runtime.CreateManifestList(fmt.Sprintf("localhost/control-test-list-%d", imageCounter.Add(1)))
	require.NoError(t, err)
	_, err = list.Add(t.Context(), id, &libimage.ManifestListAddOptions{})
	require.NoError(t, err)
}

func diskUsage(t *testing.T, srv *controlServer) map[string]*controlapi.UsageRecord {
	t.Helper()
	resp, err := srv.DiskUsage(t.Context(), &controlapi.DiskUsageRequest{})
	require.NoError(t, err)
	byID := make(map[string]*controlapi.UsageRecord, len(resp.GetRecord()))
	for _, rec := range resp.GetRecord() {
		byID[rec.GetID()] = rec
	}
	return byID
}

func exists(t *testing.T, store storage.Store, id string) bool {
	t.Helper()
	_, err := store.Image(id)
	if errors.Is(err, storage.ErrImageUnknown) {
		return false
	}
	require.NoError(t, err)
	return true
}

func TestDiskUsageRequestValidation(t *testing.T) {
	srv := newTestServer(t, newTestStore(t))
	for _, tc := range []struct {
		name string
		req  *controlapi.DiskUsageRequest
		code codes.Code
	}{
		{"nil request", nil, codes.InvalidArgument},
		{"filter", &controlapi.DiskUsageRequest{Filter: []string{"type==regular"}}, codes.Unimplemented},
		{"age limit", &controlapi.DiskUsageRequest{AgeLimit: int64(time.Hour)}, codes.Unimplemented},
	} {
		t.Run(tc.name, func(t *testing.T) {
			_, err := srv.DiskUsage(t.Context(), tc.req)
			assert.Equal(t, tc.code, status.Code(err))
		})
	}
}

// expected is what a scenario expects for one record
type expected struct {
	inUse  bool
	shared bool
	parent string
}

// Each scenario returns the records DiskUsage should report, by image ID
func TestDiskUsageInUse(t *testing.T) {
	for _, tc := range []struct {
		name  string
		setup func(t *testing.T, store storage.Store, srv *controlServer) map[string]expected
	}{
		{"empty store", func(*testing.T, storage.Store, *controlServer) map[string]expected {
			return map[string]expected{}
		}},
		{"chain under a tag", func(t *testing.T, store storage.Store, _ *controlServer) map[string]expected {
			c := chain(t, store, 3)
			untag(t, store, c[0], c[1])
			return map[string]expected{
				c[0]: {shared: true},
				c[1]: {shared: true, parent: c[0]},
				c[2]: {shared: true, parent: c[1]},
			}
		}},
		{"abandoned chain", func(t *testing.T, store storage.Store, _ *controlServer) map[string]expected {
			c := chain(t, store, 3)
			untag(t, store, c...)
			return map[string]expected{
				c[0]: {},
				c[1]: {parent: c[0]},
				c[2]: {parent: c[1]},
			}
		}},
		{"container on middle image", func(t *testing.T, store storage.Store, _ *controlServer) map[string]expected {
			c := chain(t, store, 3)
			untag(t, store, c...)
			_, err := store.CreateContainer("", nil, c[1], "", "", nil)
			require.NoError(t, err)
			return map[string]expected{
				c[0]: {inUse: true},
				c[1]: {inUse: true, parent: c[0]},
				c[2]: {parent: c[1]},
			}
		}},
		{"branch with one tagged side", func(t *testing.T, store storage.Store, _ *controlServer) map[string]expected {
			base := commitImage(t, store, "scratch", false)
			left := commitImage(t, store, base, false) // stays tagged
			right := commitImage(t, store, base, false)
			untag(t, store, base, right)
			return map[string]expected{
				base:  {shared: true},
				left:  {shared: true, parent: base},
				right: {parent: base},
			}
		}},
		// The tagged list itself isn't a record
		{"manifest list instance with child", func(t *testing.T, store storage.Store, srv *controlServer) map[string]expected {
			c := chain(t, store, 3)
			untag(t, store, c...)
			addToManifestList(t, srv, c[1])
			return map[string]expected{
				c[0]: {inUse: true},
				c[1]: {inUse: true, parent: c[0]},
				c[2]: {parent: c[1]},
			}
		}},
	} {
		t.Run(tc.name, func(t *testing.T) {
			store := newTestStore(t)
			srv := newTestServer(t, store)
			want := tc.setup(t, store, srv)

			recs := diskUsage(t, srv)
			require.Len(t, recs, len(want))
			for id, w := range want {
				require.Contains(t, recs, id)
				rec := recs[id]
				assert.Equal(t, w.inUse, rec.GetInUse(), "InUse of %s", id)
				assert.Equal(t, w.shared, rec.GetShared(), "Shared of %s", id)
				if w.parent == "" {
					assert.Empty(t, rec.GetParents(), "Parents of %s", id)
				} else {
					assert.Equal(t, []string{w.parent}, rec.GetParents(), "Parents of %s", id)
				}
				assert.Equal(t, recordTypeRegular, rec.GetRecordType())
				assert.NotNil(t, rec.GetCreatedAt())
				assert.Nil(t, rec.GetLastUsedAt(), "not tracked by buildah")
			}
		})
	}
}

// a config-only step reuses its parent's top layer and must not count it
// again, so it reports only its own big data
func TestDiskUsageSize(t *testing.T) {
	store := newTestStore(t)
	srv := newTestServer(t, store)
	base := commitImage(t, store, "scratch", false)
	meta := commitImage(t, store, base, true)
	untag(t, store, base, meta)
	require.Equal(t, topLayer(t, store, base), topLayer(t, store, meta), "harness assumption: EmptyLayer reuses the parent's top layer")

	recs := diskUsage(t, srv)
	require.Len(t, recs, 2)
	assert.Equal(t, prunableSize(t, store, base), recs[base].GetSize())
	assert.Equal(t, bigDataSize(t, store, meta), recs[meta].GetSize(), "only its own big data")
}

// Each case runs against two untagged images, base <- child, with one store
// call failing
func TestDiskUsageStoreErrors(t *testing.T) {
	errBoom := errors.New("boom")
	for _, tc := range []struct {
		name     string
		wrap     func(t *testing.T, store storage.Store, ids []string, cancel context.CancelFunc) *faultyStore
		wantCode codes.Code
		wantLen  int
	}{
		{
			// removed between ListImages and Layer: drop that record only
			name: "layer removed",
			wrap: func(t *testing.T, store storage.Store, ids []string, _ context.CancelFunc) *faultyStore {
				return &faultyStore{Store: store, layerErr: map[string]error{topLayer(t, store, ids[1]): storage.ErrLayerUnknown}}
			},
			wantLen: 1,
		},
		{
			// any other Layer error fails the call rather than reporting 0
			name: "size error",
			wrap: func(t *testing.T, store storage.Store, ids []string, _ context.CancelFunc) *faultyStore {
				return &faultyStore{Store: store, layerErr: map[string]error{topLayer(t, store, ids[0]): errBoom}}
			},
			wantCode: codes.Internal,
		},
		{
			name: "containers error",
			wrap: func(_ *testing.T, store storage.Store, _ []string, _ context.CancelFunc) *faultyStore {
				return &faultyStore{Store: store, containersErr: errBoom}
			},
			wantCode: codes.Internal,
		},
		{
			// cancelling during the first Layer must stop the loop before
			// the second record
			name: "cancelled mid-loop",
			wrap: func(_ *testing.T, store storage.Store, _ []string, cancel context.CancelFunc) *faultyStore {
				return &faultyStore{Store: store, onLayer: cancel}
			},
			wantCode: codes.Canceled,
		},
	} {
		t.Run(tc.name, func(t *testing.T) {
			store := newTestStore(t)
			ids := chain(t, store, 2)
			untag(t, store, ids...)
			ctx, cancel := context.WithCancel(t.Context())
			defer cancel()
			srv := newTestServer(t, tc.wrap(t, store, ids, cancel))

			resp, err := srv.DiskUsage(ctx, &controlapi.DiskUsageRequest{})
			if tc.wantCode != codes.OK {
				assert.Equal(t, tc.wantCode, status.Code(err), "%v", err)
				return
			}
			require.NoError(t, err)
			assert.Len(t, resp.GetRecord(), tc.wantLen)
		})
	}
}

// pruneStream collects what Prune sends, or fails every Send with err
type pruneStream struct {
	grpc.ServerStream
	ctx  context.Context
	err  error
	sent []*controlapi.UsageRecord
}

func (s *pruneStream) Context() context.Context { return s.ctx }

func (s *pruneStream) Send(rec *controlapi.UsageRecord) error {
	if s.err != nil {
		return s.err
	}
	s.sent = append(s.sent, rec)
	return nil
}

func (s *pruneStream) ids() []string {
	ids := make([]string, 0, len(s.sent))
	for _, rec := range s.sent {
		ids = append(ids, rec.GetID())
	}
	return ids
}

func TestPruneRequestValidation(t *testing.T) {
	srv := newTestServer(t, newTestStore(t))
	for _, tc := range []struct {
		name string
		req  *controlapi.PruneRequest
		code codes.Code
	}{
		{"nil request", nil, codes.InvalidArgument},
		{"filter", &controlapi.PruneRequest{Filter: []string{"type==regular"}}, codes.Unimplemented},
		{"negative keep duration", &controlapi.PruneRequest{KeepDuration: -1}, codes.InvalidArgument},
		{"negative reserved space", &controlapi.PruneRequest{ReservedSpace: -1}, codes.InvalidArgument},
		{"negative max used space", &controlapi.PruneRequest{MaxUsedSpace: -1}, codes.InvalidArgument},
		{"negative min free space", &controlapi.PruneRequest{MinFreeSpace: -1}, codes.InvalidArgument},
		{"keep duration", &controlapi.PruneRequest{KeepDuration: int64(time.Hour)}, codes.OK},
		{"space limits", &controlapi.PruneRequest{ReservedSpace: 1, MaxUsedSpace: 1, MinFreeSpace: 1}, codes.OK},
		{"all", &controlapi.PruneRequest{All: true}, codes.OK},
	} {
		t.Run(tc.name, func(t *testing.T) {
			err := srv.Prune(tc.req, &pruneStream{ctx: t.Context()})
			assert.Equal(t, tc.code, status.Code(err))
		})
	}
}

// Prune removes exactly the records DiskUsage reports as neither in use nor
// shared, across every way an image can be protected
func TestPrune(t *testing.T) {
	store := newTestStore(t)
	srv := newTestServer(t, store)

	tagged := chain(t, store, 3)
	untag(t, store, tagged[0], tagged[1])
	abandoned := chain(t, store, 2)
	untag(t, store, abandoned...)
	withCtr := commitImage(t, store, "scratch", false)
	untag(t, store, withCtr)
	_, err := store.CreateContainer("", nil, withCtr, "", "", nil)
	require.NoError(t, err)
	// Removing aboveCtr makes withCtr dangling, so libimage tries to remove it
	// too and gets ErrImageUsedByContainer, which Prune must not return
	aboveCtr := commitImage(t, store, withCtr, false)
	untag(t, store, aboveCtr)
	listed := chain(t, store, 3)
	untag(t, store, listed...)
	addToManifestList(t, srv, listed[1])

	removed := []string{abandoned[0], abandoned[1], listed[2], aboveCtr}
	kept := []string{tagged[0], tagged[1], tagged[2], withCtr, listed[0], listed[1]}

	before := diskUsage(t, srv)
	stream := &pruneStream{ctx: t.Context()}
	require.NoError(t, srv.Prune(&controlapi.PruneRequest{}, stream))

	assert.ElementsMatch(t, removed, stream.ids())
	for _, rec := range stream.sent {
		assert.Positive(t, rec.GetSize(), "%s freed nothing", rec.GetID())
		prev, ok := before[rec.GetID()]
		require.True(t, ok, "%s was not in DiskUsage", rec.GetID())
		assert.False(t, prev.GetInUse() || prev.GetShared(), "%s was in use or shared", rec.GetID())
		assert.Equal(t, prev.GetSize(), rec.GetSize(), "%s: DiskUsage size and freed size differ", rec.GetID())
	}
	for _, id := range removed {
		assert.False(t, exists(t, store, id), "%s should be removed", id)
	}
	for _, id := range kept {
		assert.True(t, exists(t, store, id), "%s should be kept", id)
	}

	// nothing is left to remove the second time
	stream = &pruneStream{ctx: t.Context()}
	require.NoError(t, srv.Prune(&controlapi.PruneRequest{}, stream))
	assert.Empty(t, stream.sent)

	// All has no additional effect: shared images have children, and tagged
	// images are never removed
	stream = &pruneStream{ctx: t.Context()}
	require.NoError(t, srv.Prune(&controlapi.PruneRequest{All: true}, stream))
	assert.Empty(t, stream.sent)
	for _, id := range kept {
		assert.True(t, exists(t, store, id), "%s should be kept", id)
	}
}

// Space limits and KeepDuration, each against three independent untagged
// images created oldest first
func TestPruneLimits(t *testing.T) {
	for _, tc := range []struct {
		name        string
		req         func(sizes []int64) *controlapi.PruneRequest
		wantRemoved []int // indexes into the three images, oldest first
	}{
		{
			name:        "no limits",
			req:         func([]int64) *controlapi.PruneRequest { return &controlapi.PruneRequest{} },
			wantRemoved: []int{0, 1, 2},
		},
		{
			// room for the two newest plus half of the oldest: only the oldest goes
			name: "max used space removes oldest first",
			req: func(s []int64) *controlapi.PruneRequest {
				return &controlapi.PruneRequest{MaxUsedSpace: s[1] + s[2] + s[0]/2}
			},
			wantRemoved: []int{0},
		},
		{
			name: "max used space above total",
			req: func(s []int64) *controlapi.PruneRequest {
				return &controlapi.PruneRequest{MaxUsedSpace: s[0] + s[1] + s[2]}
			},
		},
		{
			// reserved space wins over a max used space that would remove everything
			name: "reserved space",
			req: func(s []int64) *controlapi.PruneRequest {
				return &controlapi.PruneRequest{MaxUsedSpace: 1, ReservedSpace: s[0] + s[1] + s[2]}
			},
		},
		{
			name: "min free space already satisfied",
			req:  func([]int64) *controlapi.PruneRequest { return &controlapi.PruneRequest{MinFreeSpace: 1} },
		},
		{
			name: "keep duration covers every image",
			req: func([]int64) *controlapi.PruneRequest {
				return &controlapi.PruneRequest{KeepDuration: int64(time.Hour)}
			},
		},
	} {
		t.Run(tc.name, func(t *testing.T) {
			store := newTestStore(t)
			srv := newTestServer(t, store)
			ids := independent(t, store, 3)
			sizes := make([]int64, len(ids))
			for i, id := range ids {
				sizes[i] = prunableSize(t, store, id)
			}

			stream := &pruneStream{ctx: t.Context()}
			require.NoError(t, srv.Prune(tc.req(sizes), stream))

			var want []string
			for _, i := range tc.wantRemoved {
				want = append(want, ids[i])
			}
			assert.ElementsMatch(t, want, stream.ids())
			for i, id := range ids {
				assert.Equal(t, !slices.Contains(tc.wantRemoved, i), exists(t, store, id), "image %d", i)
			}
		})
	}
}

// Each case prunes three independent untagged images with one thing going
// wrong, so the outcome doesn't depend on removal order
func TestPruneFailures(t *testing.T) {
	errBoom := errors.New("boom")
	for _, tc := range []struct {
		name        string
		setup       func(s *faultyStore, stream *pruneStream, ids []string)
		wantCode    codes.Code
		wantSent    []int // indexes of images reported
		wantRemoved []int // indexes of images gone from the store
	}{
		{
			// a removal failure is returned, but the other images are still
			// removed and reported
			name: "delete error",
			setup: func(s *faultyStore, _ *pruneStream, ids []string) {
				s.deleteImage = func(id string) error {
					if id == ids[1] {
						return errBoom
					}
					return nil
				}
			},
			wantCode:    codes.Internal,
			wantSent:    []int{0, 2},
			wantRemoved: []int{0, 2},
		},
		{
			// an image that picked up a container after it was selected is
			// skipped without failing the prune
			name: "used by container",
			setup: func(s *faultyStore, _ *pruneStream, ids []string) {
				s.deleteImage = func(id string) error {
					if id == ids[1] {
						return storage.ErrImageUsedByContainer
					}
					return nil
				}
			},
			wantCode:    codes.OK,
			wantSent:    []int{0, 2},
			wantRemoved: []int{0, 2},
		},
		{
			// a send failure stops reporting but not removing
			name: "send error",
			setup: func(_ *faultyStore, stream *pruneStream, _ []string) {
				stream.err = errBoom
			},
			wantCode:    codes.Internal,
			wantRemoved: []int{0, 1, 2},
		},
		{
			// a status from Send, like a client going away, keeps its code
			name: "send status",
			setup: func(_ *faultyStore, stream *pruneStream, _ []string) {
				stream.err = status.Error(codes.Unavailable, "gone")
			},
			wantCode:    codes.Unavailable,
			wantRemoved: []int{0, 1, 2},
		},
	} {
		t.Run(tc.name, func(t *testing.T) {
			store := newTestStore(t)
			ids := independent(t, store, 3)
			s := &faultyStore{Store: store}
			stream := &pruneStream{ctx: t.Context()}
			tc.setup(s, stream, ids)
			srv := newTestServer(t, s)

			err := srv.Prune(&controlapi.PruneRequest{}, stream)
			assert.Equal(t, tc.wantCode, status.Code(err), "%v", err)
			if tc.wantCode == codes.Internal {
				assert.ErrorContains(t, err, "boom")
			}

			var want []string
			for _, i := range tc.wantSent {
				want = append(want, ids[i])
			}
			assert.ElementsMatch(t, want, stream.ids())
			for i, id := range ids {
				assert.Equal(t, slices.Contains(tc.wantRemoved, i), !exists(t, store, id), "image %d", i)
			}
		})
	}
}
