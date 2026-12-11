import Foundation

/// Read-only git checkout metadata resolved directly from `.git` without spawning any subprocesses.
public struct GitContext: Codable, Equatable, Hashable, Sendable {
    /// Directory containing the active `.git` directory or `.git` worktree file.
    /// Two sessions with distinct `checkoutRoot` paths (such as separate `git worktree` checkouts)
    /// operate on separate working trees and do not collide.
    public let checkoutRoot: String
    /// Current branch name (or 7-character short SHA when detached).
    public let branch: String?
    /// `true` when `.git` is a gitdir pointer file created by `git worktree`.
    public let isWorktree: Bool

    public init(checkoutRoot: String, branch: String?, isWorktree: Bool) {
        self.checkoutRoot = checkoutRoot
        self.branch = branch
        self.isWorktree = isWorktree
    }

    /// Resolves git branch and worktree checkout root from `workingDirectory` by walking up
    /// at most 16 parent directories. Never throws and never launches external commands.
    public static func resolve(workingDirectory: String?) -> GitContext? {
        guard let workingDirectory, !workingDirectory.isEmpty else { return nil }
        let fm = FileManager.default
        var current = URL(fileURLWithPath: workingDirectory, isDirectory: true).standardizedFileURL

        // If the working directory itself doesn't exist yet (e.g. unit-test synthetic path), stop cleanly.
        var isDir = ObjCBool(false)
        guard fm.fileExists(atPath: current.path, isDirectory: &isDir), isDir.boolValue else {
            return nil
        }

        for _ in 0..<16 {
            let dotGit = current.appendingPathComponent(".git")
            var dotGitIsDir = ObjCBool(false)
            if fm.fileExists(atPath: dotGit.path, isDirectory: &dotGitIsDir) {
                if dotGitIsDir.boolValue {
                    let headURL = dotGit.appendingPathComponent("HEAD")
                    let branch = readHeadBranch(at: headURL)
                    return GitContext(checkoutRoot: current.path, branch: branch, isWorktree: false)
                } else if let content = try? String(contentsOf: dotGit, encoding: .utf8),
                          let gitDirURL = parseGitDirPointer(content, relativeTo: current) {
                    let headURL = gitDirURL.appendingPathComponent("HEAD")
                    let branch = readHeadBranch(at: headURL)
                    return GitContext(checkoutRoot: current.path, branch: branch, isWorktree: true)
                }
            }

            let parent = current.deletingLastPathComponent().standardizedFileURL
            if parent.path == current.path || parent.path.isEmpty {
                break
            }
            current = parent
        }
        return nil
    }

    private static func parseGitDirPointer(_ content: String, relativeTo repoDir: URL) -> URL? {
        for rawLine in content.split(separator: "\n") {
            let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.lowercased().hasPrefix("gitdir:") {
                let rawPath = trimmed.dropFirst("gitdir:".count).trimmingCharacters(in: .whitespaces)
                guard !rawPath.isEmpty else { return nil }
                if rawPath.hasPrefix("/") {
                    return URL(fileURLWithPath: rawPath, isDirectory: true).standardizedFileURL
                }
                return repoDir.appendingPathComponent(rawPath, isDirectory: true).standardizedFileURL
            }
        }
        return nil
    }

    private static func readHeadBranch(at headURL: URL) -> String? {
        guard let raw = try? String(contentsOf: headURL, encoding: .utf8) else {
            return nil
        }
        let line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if line.isEmpty { return nil }

        let refPrefix = "ref:"
        if line.hasPrefix(refPrefix) {
            let ref = line.dropFirst(refPrefix.count).trimmingCharacters(in: .whitespaces)
            if ref.hasPrefix("refs/heads/") {
                return String(ref.dropFirst("refs/heads/".count))
            }
            if ref.hasPrefix("refs/tags/") {
                return String(ref.dropFirst("refs/tags/".count))
            }
            return ref
        }

        // Detached HEAD SHA -> show compact 7-char hash
        let isHex = line.count >= 7 && line.allSatisfy(\.isHexDigit)
        return isHex ? String(line.prefix(7)) : line
    }
}
