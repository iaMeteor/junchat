# Scripts

## Create screen templates
New screen flows are currently using the MVVM-Coordinator pattern. Run [Tools/Scripts/createScreen.sh](Tools/Scripts/createScreen.sh) to create a new screen and all its required dependencies.

Usage:
```
./createScreen.sh Folder MyScreenName
```

After that run `xcodegen` to regenerate the project.  

`createScreen.sh` script will create:

- `Folder` within the `/ElementX/Sources/Screens/`. Files inside will be named `MyScreenNameXxx`.
- `MyScreenNameScreenUITests.swift` within `UITests/Sources`
- `MyScreenNameViewModelTests.swift` within `UnitTests/Sources/Unit`

## Run local Xcode builds safely

Use `Tools/Scripts/run_xcodebuild.sh` instead of calling `xcodebuild`
directly. It reuses one DerivedData cache per worktree, serializes all local
ElementX Xcode builds, applies per-worktree and total disk/cache budgets, detects
orphaned temporary output, and removes its temporary result bundle on every
normal or signalled exit.

```bash
Tools/Scripts/run_xcodebuild.sh test \
  -scheme UnitTests \
  -destination 'platform=iOS Simulator,name=iPhone 17,OS=26.4.1,arch=arm64'
```

For a clean temporary-cache validation, set `ELEMENTX_ISOLATED_BUILD=1`; the
isolated DerivedData remains globally serialized, is created under the system
temporary directory, and is removed automatically. Use `--print-paths` to
inspect the stable worktree cache without starting a build.
