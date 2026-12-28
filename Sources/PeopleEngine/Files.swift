import Foundation

func checkPrivate(_ url: URL, folder: Bool = false) throws {
  var s = stat()
  guard lstat(url.path, &s) == 0, s.st_uid == getuid(), (s.st_mode & 0o077) == 0,
    (s.st_mode & S_IFMT) == (folder ? S_IFDIR : S_IFREG),
    url.standardizedFileURL.path == url.resolvingSymlinksInPath().path
  else { throw Problem.access }
}

func atomicSave(_ bytes: Data, to url: URL) throws {
  let parent = url.deletingLastPathComponent()
  let temp = parent.appendingPathComponent(".tmp-" + UUID().uuidString)
  let fd = open(temp.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
  guard fd >= 0 else { throw Problem.access }
  let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
  defer { try? FileManager.default.removeItem(at: temp) }
  try handle.write(contentsOf: bytes)
  try handle.synchronize()
  try handle.close()
  guard rename(temp.path, url.path) == 0 else { throw Problem.access }
  let dir = open(parent.path, O_RDONLY | O_DIRECTORY)
  if dir >= 0 {
    _ = fsync(dir)
    close(dir)
  }
}
