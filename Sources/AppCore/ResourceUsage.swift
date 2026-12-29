import ContainerKit
import Foundation

/// Image reference parsing/normalization (the one parser; `ResourceValidator.imageReference` uses its host rule).
/// The CLI reports local builds as `name:tag` in `image ls` but containers created from them as
/// `docker.io/library/name:tag`, so "in use" matching compares canonical forms.
public enum ImageReferenceName {
    /// Whether the first path component of a reference is a registry host (`ghcr.io`, `localhost:5000`, `[::1]:5000`).
    public static func isRegistryHost<S: StringProtocol>(_ component: S) -> Bool {
        component.contains(".") || component.contains(":") || component == "localhost" || component.hasPrefix("[")
    }

    /// `alpine` → `docker.io/library/alpine:latest`, `docker.io/nginx` → `docker.io/library/nginx:latest`,
    /// `ghcr.io/x/y` → `ghcr.io/x/y:latest`. Digest refs keep the digest.
    public static func canonical(_ reference: String) -> String {
        var ref = reference.trimmingCharacters(in: .whitespaces)
        var digest = ""
        if let at = ref.firstIndex(of: "@") {
            digest = String(ref[at...])
            ref = String(ref[..<at])
        }
        let parts = ref.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false)
        let hasRegistry = parts.count == 2 && isRegistryHost(parts[0])
        if !hasRegistry {
            ref = ref.contains("/") ? "docker.io/\(ref)" : "docker.io/library/\(ref)"
        } else if parts[0] == "docker.io" || parts[0] == "index.docker.io" || parts[0] == "registry-1.docker.io" {
            let path = parts[1]
            ref = path.contains("/") ? "docker.io/\(path)" : "docker.io/library/\(path)"
        }
        let hasTag = ref.lastIndex(of: ":").map { !ref[$0...].contains("/") && !ref[$0...].contains("]") } ?? false
        if !hasTag && digest.isEmpty { ref += ":latest" }
        return ref + digest
    }

    /// Registry host of `reference` (`docker.io` when none is given).
    public static func registry(of reference: String) -> String {
        let canonical = canonical(reference)
        return String(canonical.split(separator: "/").first ?? "docker.io")
    }

    /// Short name (`alpine:3.22`, `ghcr.io/x/y:1`) to pull a local image again, or `nil` when no registry has it
    /// under that name. The runtime stores a pulled image with its registry host (`docker.io/library/alpine:3.22`)
    /// and a local build under the tag it was given (`acdemo-api:latest`); an untagged image has no tag to pull.
    public static func pullable(_ image: Image) -> String? {
        let parts = image.reference.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false)
        guard parts.count == 2, isRegistryHost(parts[0]), let tag = image.tag else { return nil }
        return "\(image.repository):\(tag)"
    }

    /// Whether two references name the same image.
    public static func same(_ a: String, _ b: String) -> Bool { a == b || canonical(a) == canonical(b) }
}

/// Container ↔ resource relationships for the Images / Volumes / Networks tables. Pure, so tests can feed fixtures.
public enum ResourceUsage {
    /// Containers using `image`: canonical reference match, or — for containers created from a digest-pinned
    /// reference (`name@sha256:…`) — a match on the image's index or per-platform manifest digest.
    public static func containers(using image: Image, in containers: [Container]) -> [Container] {
        let target = ImageReferenceName.canonical(image.reference)
        let digests = Set([image.configuration.descriptor.digest] + image.variants.map(\.digest))
        return containers.filter { c in
            if ImageReferenceName.canonical(c.imageReference) == target { return true }
            guard c.imageReference.contains("@") else { return false }
            let pinned = String(
                c.imageReference[c.imageReference.index(after: c.imageReference.firstIndex(of: "@")!)...])
            return digests.contains(pinned) || digests.contains(c.configuration.image.descriptor.digest)
        }
    }

    /// Containers mounting `volume` (mounts whose type is `.volume(name:)`).
    public static func containers(mounting volume: Volume, in containers: [Container]) -> [Container] {
        containers.filter { $0.configuration.mounts.contains { $0.type.volumeName == volume.name } }
    }

    /// Containers attached to `network` — by runtime status first, falling back to the configured attachments
    /// for stopped containers.
    public static func containers(attachedTo network: Network, in containers: [Container]) -> [Container] {
        containers.filter { c in
            if let status = c.status, !status.networks.isEmpty {
                return status.networks.contains { $0.network == network.name }
            }
            return c.configuration.networks.contains { $0.network == network.name }
        }
    }

    /// Whether the image has no tag (dangling / `<none>`).
    public static func isUntagged(_ image: Image) -> Bool {
        image.tag == nil || image.reference.hasSuffix(":<none>") || image.reference.isEmpty
    }
}

/// Shortens a Dockerfile history `created_by` line for display.
public enum LayerHistoryText {
    public static func shorten(_ createdBy: String, limit: Int = 140) -> String {
        var s = createdBy.trimmingCharacters(in: .whitespacesAndNewlines)
        for prefix in ["/bin/sh -c #(nop) ", "/bin/sh -c ", "|"] where s.hasPrefix(prefix) {
            s = String(s.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces)
            if prefix == "|" { s = String(s.drop { $0.isNumber }).trimmingCharacters(in: .whitespaces) }
        }
        if s.hasPrefix("RUN /bin/sh -c ") { s = "RUN " + s.dropFirst("RUN /bin/sh -c ".count) }
        s = s.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
        s = s.replacingOccurrences(of: " # buildkit", with: "")
        return s.count > limit ? String(s.prefix(limit - 1)) + "…" : s
    }
}
