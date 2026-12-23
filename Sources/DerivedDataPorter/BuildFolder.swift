import CryptoKit
import Foundation

/// Questions about a build folder that need no relocation.
public enum BuildFolder {
    /// The files below `folder` that mention any of the absolute `paths`: in plain or in
    /// JSON-escaped spelling, as file lists write a path with a space, or packed as precompiled
    /// modules keep them.
    ///
    /// A path counts with everything below it. What stands beside it under a name that begins
    /// with its own, `/work/AppAShared` beside `/work/AppA`, is another path and does not count.
    public static func files(in folder: String, mentioning paths: [String]) -> [String] {
        let folders = PathMapping.folderPairs(paths.map(canonicalPath).map { ($0, $0) })
        return Relocator.leftovers(
            at: canonicalPath(folder), patterns: PathMapping.patterns(finding: folders, escaped: true),
            packed: PackedStrings.patterns(finding: folders))
    }

    /// The file name of the index-store unit for an output path as the compiler recorded it.
    public static func indexUnitName(forOutputPath outputPath: String) -> String {
        IndexStoreRelocator.unitName(forOutputPath: outputPath)
    }

    /// The 28 letters that end the name of the folder Xcode keeps for a project in its
    /// DerivedData location, `<name>-<letters>`. They stand for the path of what is opened: a
    /// project, a workspace, or the folder of a package.
    public static func xcodeFolderSuffix(forPath path: String) -> String {
        let path = URL(fileURLWithPath: path).standardizedFileURL.path
        let digest = Array(Insecure.MD5.hash(data: Data(path.utf8)))
        // Each half of the hash is a number, written with the letters a to z as its 26 digits.
        return [digest[..<8], digest[8...]].map { half in
            var number = half.reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
            var letters: [UInt8] = []
            for _ in 0..<14 {
                letters.append(UInt8(ascii: "a") + UInt8(number % 26))
                number /= 26
            }
            return String(decoding: letters.reversed(), as: UTF8.self)
        }.joined()
    }
}
