# Notes on relocating Xcode build data

What was learned while making a DerivedData folder usable from a second checkout.
Everything here was observed with Xcode 27.2 (Swift 6.4.2, swift-build as of `swift-6.3-RELEASE`).

| Document | Content |
| --- | --- |
| [How it works](How-It-Works.md) | The steps of a relocation and why each one exists |
| [Signatures](Signatures.md) | The hashes the build system derives from paths, with their formulas |
| [Modules](Modules.md) | Why module file names depend on paths, and the step that gives the modules their new names |
| [Index](Index.md) | Index store, IndexStoreDB, sourcekit-lsp and Xcode.app |
| [Results](Results.md) | Measurements, how to reproduce them, an audit against builds from nothing, what is untested |
| [Investigation notes](Investigation-Notes.md) | Pitfalls and the techniques that found them |
