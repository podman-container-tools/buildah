## OVERVIEW
This document provides details on Buildah's threat model. It is meant to provide assistance to security researchers and/or LLM agents performing fuzzing or other analysis to identify security issues in the project.
This document is focused purely on the most recent version of Buildah. It covers the operation of Buildah in all applicable modes (root and rootless).

Supply chain attacks are explicitly *excluded* from this threat model, but should still be reported using the security reporting process.

## CORE TENETS
* User input is always completely trusted. This includes the Dockerfile. If the user runs a Dockerfile that sends all content in the build context to a remote server and sets `/` as the build context, that is entirely valid and not a vulnerability. We trust that the user has reviewed the Dockerfile and command they are running and understands what they are doing. An exception is if Buildah's handling of the Dockerfile or any command acts in a way that a reasonable user would not expect, which could constitute a vulnerability. A user running a Dockerfile that builds and runs a malicious binary is not a vulnerability, while a Dockerfile that uses a seemingly innocuous path in a `ADD` instruction to overwrite content on the host or copy files that are not clearly specified is a vulnerability.
* Container isolation is requested by Buildah, configured by the OCI runtime, and enforced by the Linux kernel. Buildah is responsible for creating a secure default configuration and passing it to the OCI runtime. Issues with this configuration that allow access or modification to the host system are Buildah vulnerabilities; all other isolation issues are not.

## TRUST BOUNDARIES
### Container-Host Boundary
Buildah creates images using content from the host.
There are two broad ways it does this.
The first is via running a defined build plan contained in a Dockerfile or Containerfile.
The second is via a series of separate scripting commands - `buildah from`, `buildah add`, etc.
Both of these begin by creating a container to build within based on a user-specified source (an existing image or bare filesystem).
The safety and integrity of the base image is a supply chain problem delegated to the user, and *excluded* from this threat model.
The container mostly functions as a confined filesystem to copy files into, but commands can also be run within it (`RUN` instructions in a Dockerfile, or `buildah run`).
When running commands, the container uses standard OCI container isolation, including namespaces, cgroups, capabilities, seccomp filters, and SELinux/AppArmor labeling.
Any issue allowing a command run within the container to modify the host, excluding explicit user intention (e.g. host directories mounted into the build container), is a vulnerability.

Some Buildah commands can also retrieve data to add to the container from remote locations, including HTTP servers and Git repositories.
These retrievals are done on the host, then added to the build container.
Some may also use credentials (e.g. SSH).
Any issue allowing a command retrieving remote data to access or modify the host, or any issue that allows credentials from the request into the container, is a vulnerability.

As a build tool, Buildah, by necessity, has many commands which mingle content from both the host and container.
As such, these operations cross the container-host trust boundary.
For all of these operations, ensuring proper sanitization of paths is critical.
Attacks using symlinks to allow these operations to perform unexpected writes outside the container are common vulnerabilities in Buildah.
In general, any unexpected access or changes to the host from the container during image builds are considered vulnerabilities.
Any addition of host content into the build container outside of explicit user intention is also considered a vulnerability.
TOCTOU attacks are a concern with scripting commands, where `buildah run` can be run at the same time as commands like `buildah add`, allowing malicious processes within the container to modify paths in active use.

During builds, layers can be cached and reused by subsequent build steps.
Caching can be performed automatically when images are built with layers, or manually via `--cache-to` and `--cache-from` (which cache to an OCI registry).
Cache poisoning attacks that cause Buildah to unexpectedly or incorrectly use a layer as cache are considered vulnerabilities.

### API Boundary
Buildah optionally exposes a gRPC API, accessible via local Unix socket.
Access to the API is considered inherently privileged, as any user with access has the ability to perform arbitrary changes to the host system with the privileges of the user running the API service.
As such, almost all issues with the gRPC API are treated as bugs, *not* vulnerabilities.

### Secrets: Secrets to Containers Boundary
Buildah commands should not show the value of a secret without explicit user request; e.g. `buildah inspect` showing the value of a secret environment variable would be a vulnerability.
Secrets should never be leaked into a created image without the user explicitly adding them.

### Host-OCI Registry Boundary
Access to external OCI registries is a trust boundary, but the threat model for this is discussed in a separate document.

### Host-Image Boundary
Once an image has been pulled from the registry, it should remain confined in Buildah's storage.

## OUT OF SCOPE
* Buildah offers several types of isolation for processes run within the build container. One of these is `chroot` (specified with `buildah run --isolation=chroot` or `buildah build --isolation=chroot`). The `chroot` isolation is meant for environments where normal containers cannot be run - most notably, within other containers. Due to the technologies in use and the constraints it must operate under, it fundamentally cannot offer the same degree of isolation that the OCI isolations can. As such, breakouts from `chroot` isolation are not considered vulnerabilities.
