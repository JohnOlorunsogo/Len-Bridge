#!/usr/bin/env swift
// Native Swift Xcode project configurator for LensBridge macOS Host + CameraExtension + AudioDriver.
// Uses Xcode 16+ PBXFileSystemSynchronizedRootGroup (objectVersion 77) so source files in
// Runner/Media and CameraExtension are automatically synchronized from disk.

import Foundation

let fm = FileManager.default
let rootDir = URL(fileURLWithPath: fm.currentDirectoryPath)
let pbxPath = rootDir.appendingPathComponent("apps/macos_app/macos/Runner.xcodeproj/project.pbxproj")

guard let data = try? Data(contentsOf: pbxPath) else {
  fputs("ERROR: Could not read \(pbxPath.path)\n", stderr)
  exit(1)
}

var format = PropertyListSerialization.PropertyListFormat.openStep
guard
  var plist = try PropertyListSerialization.propertyList(
    from: data,
    options: [.mutableContainersAndLeaves],
    format: &format
  ) as? [String: Any],
  var objects = plist["objects"] as? [String: Any]
else {
  fputs("ERROR: Failed to parse project.pbxproj\n", stderr)
  exit(1)
}

// Deterministic 24-hex-character PBX object IDs for idempotency.
let idRunnerTarget = "33CC10EC2044A3C60003C045"
let idProjectObject = "33CC10E52044A3C60003C045"
let idMainGroup = "33CC10E42044A3C60003C045"
let idProductsGroup = "33CC10EE2044A3C60003C045"
let idRunnerGroup = "33FAB671232836740065AC1E"
let idRunnerTestsDebug = "331C80DB294CF71000263BE5"
let idRunnerTestsRelease = "331C80DC294CF71000263BE5"
let idRunnerTestsProfile = "331C80DD294CF71000263BE5"

let idRunnerMediaSyncGroup = "4C4200012026000000000001"
let idCamExtSyncGroup = "4C4200022026000000000002"
let idCamExtSyncExceptions = "4C4200032026000000000003"
let idCamExtProductRef = "4C4200042026000000000004"
let idCamExtSourcesPhase = "4C4200052026000000000005"
let idCamExtFrameworksPhase = "4C4200062026000000000006"
let idCamExtResourcesPhase = "4C4200072026000000000007"
let idCamExtConfigDebug = "4C4200082026000000000008"
let idCamExtConfigRelease = "4C4200092026000000000009"
let idCamExtConfigProfile = "4C42000A202600000000000A"
let idCamExtConfigList = "4C42000B202600000000000B"
let idCamExtTarget = "4C42000C202600000000000C"
let idCamExtProxy = "4C42000D202600000000000D"
let idCamExtDependency = "4C42000E202600000000000E"
let idEmbedSysExtBuildFile = "4C42000F202600000000000F"
let idEmbedSysExtCopyPhase = "4C4200102026000000000010"
let idAudioDriverScriptPhase = "4C4200112026000000000011"

// Upgrade objectVersion to 77 (Xcode 16+ PBXFileSystemSynchronizedRootGroup support).
plist["objectVersion"] = "77"

// 1. Runner/Media synchronized root group (relative to Runner group path = "Runner").
objects[idRunnerMediaSyncGroup] = [
  "isa": "PBXFileSystemSynchronizedRootGroup",
  "path": "Media",
  "sourceTree": "<group>",
]

// 2. CameraExtension synchronized root group + exception set for plist/entitlements/header.
objects[idCamExtSyncExceptions] = [
  "isa": "PBXFileSystemSynchronizedBuildFileExceptionSet",
  "membershipExceptions": [
    "Info.plist",
    "CameraExtension.entitlements",
    "CameraExtension-Bridging-Header.h",
  ],
  "target": idCamExtTarget,
]

objects[idCamExtSyncGroup] = [
  "isa": "PBXFileSystemSynchronizedRootGroup",
  "exceptions": [idCamExtSyncExceptions],
  "path": "CameraExtension",
  "sourceTree": "<group>",
]

// 3. CameraExtension product reference & build phases.
objects[idCamExtProductRef] = [
  "isa": "PBXFileReference",
  "explicitFileType": "wrapper.system-extension",
  "includeInIndex": "0",
  "path": "com.tekskillz.lensbridge.cameraextension.systemextension",
  "sourceTree": "BUILT_PRODUCTS_DIR",
]

objects[idCamExtSourcesPhase] = [
  "isa": "PBXSourcesBuildPhase",
  "buildActionMask": "2147483647",
  "files": [] as [String],
  "runOnlyForDeploymentPostprocessing": "0",
]

objects[idCamExtFrameworksPhase] = [
  "isa": "PBXFrameworksBuildPhase",
  "buildActionMask": "2147483647",
  "files": [] as [String],
  "runOnlyForDeploymentPostprocessing": "0",
]

objects[idCamExtResourcesPhase] = [
  "isa": "PBXResourcesBuildPhase",
  "buildActionMask": "2147483647",
  "files": [] as [String],
  "runOnlyForDeploymentPostprocessing": "0",
]

let teamId = "A94Y64M4JL"
let hostAppIdentifier = "\(teamId).com.tekskillz.lensbridge"

/// Extracts the XML property list embedded in a CMS-signed provisioning profile.
func decodeProvisioningProfile(_ raw: Data) -> [String: Any]? {
  guard let start = raw.range(of: Data("<?xml".utf8)),
        let end = raw.range(of: Data("</plist>".utf8), in: start.lowerBound..<raw.endIndex)
  else { return nil }
  return try? PropertyListSerialization.propertyList(
    from: raw.subdata(in: start.lowerBound..<end.upperBound),
    options: [],
    format: nil
  ) as? [String: Any]
}

/// True only for an unexpired macOS profile of our team whose App ID is exactly the host app
/// and which grants `com.apple.developer.system-extension.install`. Merely mentioning the
/// bundle id (an iOS profile, an app-group-only profile) is not enough: signing the host with
/// that restricted entitlement and no matching profile makes AMFI kill the app at launch.
func isLensBridgeSystemExtensionHostProfile(_ profile: [String: Any]) -> Bool {
  let platforms = (profile["Platform"] as? [String]) ?? []
  let teams = (profile["TeamIdentifier"] as? [String]) ?? []
  let entitlements = (profile["Entitlements"] as? [String: Any]) ?? [:]
  let expiry = (profile["ExpirationDate"] as? Date) ?? .distantPast
  return platforms.contains("OSX")
    && teams.contains(teamId)
    && (entitlements["com.apple.application-identifier"] as? String) == hostAppIdentifier
    && (entitlements["com.apple.developer.system-extension.install"] as? Bool) == true
    && expiry > Date()
}

func hasLocalLensBridgeProvisioningProfile() -> Bool {
  let home = URL(fileURLWithPath: NSHomeDirectory())
  var profileDirs = [
    home.appendingPathComponent("Library/Developer/Xcode/UserData/Provisioning Profiles"),
    home.appendingPathComponent("Library/MobileDevice/Provisioning Profiles"),
  ]
  // Lets a test or CI point the check at its own profiles.
  if let override = ProcessInfo.processInfo.environment["LENSBRIDGE_PROVISIONING_PROFILE_DIRS"] {
    profileDirs = override.split(separator: ":").map { URL(fileURLWithPath: String($0)) }
  }
  for dir in profileDirs {
    guard let files = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else {
      continue
    }
    for file in files where file.pathExtension == "mobileprovision" || file.pathExtension == "provisionprofile" {
      if let raw = try? Data(contentsOf: file),
         let profile = decodeProvisioningProfile(raw),
         isLensBridgeSystemExtensionHostProfile(profile)
      {
        return true
      }
    }
  }
  return false
}

let hasProvisionedSysExtProfile = hasLocalLensBridgeProvisioningProfile()

if CommandLine.arguments.contains("--print-signing-mode") {
  print(hasProvisionedSysExtProfile ? "provisioned" : "unprovisioned")
  exit(0)
}

/// Debug builds only carry the system-extension install entitlement once a profile grants it;
/// otherwise a plain `flutter run` would produce an app that macOS refuses to launch.
let debugHostEntitlements = hasProvisionedSysExtProfile
  ? "Runner/DebugSystemExtension.entitlements"
  : "Runner/DebugProfile.entitlements"

func makeCamExtBuildSettings(isDebug: Bool) -> [String: Any] {
  let useAutoSigning = !isDebug || hasProvisionedSysExtProfile
  var settings: [String: Any] = [
    "CODE_SIGN_ENTITLEMENTS": "CameraExtension/CameraExtension.entitlements",
    "CODE_SIGN_IDENTITY": "Apple Development",
    "CODE_SIGN_STYLE": useAutoSigning ? "Automatic" : "Manual",
    "CURRENT_PROJECT_VERSION": "1",
    "DEVELOPMENT_TEAM": "A94Y64M4JL",
    "ENABLE_HARDENED_RUNTIME": "YES",
    "GENERATE_INFOPLIST_FILE": "NO",
    "INFOPLIST_FILE": "CameraExtension/Info.plist",
    "LD_RUNPATH_SEARCH_PATHS": ["$(inherited)", "@executable_path/../Frameworks"],
    "MACOSX_DEPLOYMENT_TARGET": "13.0",
    "MARKETING_VERSION": "0.1.0",
    "OTHER_LDFLAGS": [
      "$(inherited)",
      "-framework", "CoreMediaIO",
      "-framework", "CoreMedia",
      "-framework", "CoreVideo",
      "-framework", "Foundation",
    ],
    "PRODUCT_BUNDLE_IDENTIFIER": "com.tekskillz.lensbridge.cameraextension",
    "PRODUCT_NAME": "com.tekskillz.lensbridge.cameraextension",
    "PROVISIONING_PROFILE_SPECIFIER": "",
    "SKIP_INSTALL": "YES",
    "SWIFT_OBJC_BRIDGING_HEADER": "CameraExtension/CameraExtension-Bridging-Header.h",
    "SWIFT_VERSION": "5.0",
  ]
  if isDebug {
    settings["SWIFT_OPTIMIZATION_LEVEL"] = "-Onone"
  } else {
    settings["SWIFT_COMPILATION_MODE"] = "wholemodule"
  }
  return settings
}

objects[idCamExtConfigDebug] = [
  "isa": "XCBuildConfiguration",
  "buildSettings": makeCamExtBuildSettings(isDebug: true),
  "name": "Debug",
]
objects[idCamExtConfigRelease] = [
  "isa": "XCBuildConfiguration",
  "buildSettings": makeCamExtBuildSettings(isDebug: false),
  "name": "Release",
]
objects[idCamExtConfigProfile] = [
  "isa": "XCBuildConfiguration",
  "buildSettings": makeCamExtBuildSettings(isDebug: false),
  "name": "Profile",
]

objects[idCamExtConfigList] = [
  "isa": "XCConfigurationList",
  "buildConfigurations": [
    idCamExtConfigDebug,
    idCamExtConfigRelease,
    idCamExtConfigProfile,
  ],
  "defaultConfigurationIsVisible": "0",
  "defaultConfigurationName": "Release",
]

objects[idCamExtTarget] = [
  "isa": "PBXNativeTarget",
  "buildConfigurationList": idCamExtConfigList,
  "buildPhases": [
    idCamExtSourcesPhase,
    idCamExtFrameworksPhase,
    idCamExtResourcesPhase,
  ],
  "buildRules": [] as [String],
  "dependencies": [] as [String],
  "fileSystemSynchronizedGroups": [idCamExtSyncGroup],
  "name": "CameraExtension",
  "productName": "com.tekskillz.lensbridge.cameraextension",
  "productReference": idCamExtProductRef,
  "productType": "com.apple.product-type.system-extension",
]

// 4. Target dependency + Embed System Extensions phase + AudioDriver/RustLibs build phase on Runner.
objects[idCamExtProxy] = [
  "isa": "PBXContainerItemProxy",
  "containerPortal": idProjectObject,
  "proxyType": "1",
  "remoteGlobalIDString": idCamExtTarget,
  "remoteInfo": "CameraExtension",
]

objects[idCamExtDependency] = [
  "isa": "PBXTargetDependency",
  "target": idCamExtTarget,
  "targetProxy": idCamExtProxy,
]

objects[idEmbedSysExtBuildFile] = [
  "isa": "PBXBuildFile",
  "fileRef": idCamExtProductRef,
  "settings": [
    "ATTRIBUTES": ["RemoveHeadersOnCopy"]
  ],
]

objects[idEmbedSysExtCopyPhase] = [
  "isa": "PBXCopyFilesBuildPhase",
  "buildActionMask": "2147483647",
  "dstPath": "Contents/Library/SystemExtensions",
  "dstSubfolderSpec": "1",
  "files": [idEmbedSysExtBuildFile],
  "name": "Embed System Extensions",
  "runOnlyForDeploymentPostprocessing": "0",
]

let audioScript = """
set -euo pipefail
if [ ! -f "$PROJECT_DIR/RustLibs/liblensbridge_ffi.a" ]; then
  "$PROJECT_DIR/../../../scripts/build_rust_macos.sh" debug
fi
DRIVER_DEST="$BUILT_PRODUCTS_DIR/$CONTENTS_FOLDER_PATH/Resources/LensBridgeAudio.driver"
mkdir -p "$DRIVER_DEST/Contents/MacOS"
cp "$PROJECT_DIR/AudioDriver/Info.plist" "$DRIVER_DEST/Contents/Info.plist"
# Universal: coreaudiod on an Intel Mac cannot load an arm64-only plug-in.
xcrun clang -std=c11 -O2 -bundle \\
  -arch arm64 -arch x86_64 -mmacosx-version-min=13.0 \\
  -framework CoreAudio -framework CoreFoundation \\
  "$PROJECT_DIR/AudioDriver/LensBridgeAudio.c" \\
  -o "$DRIVER_DEST/Contents/MacOS/LensBridgeAudio"
if [ -n "${EXPANDED_CODE_SIGN_IDENTITY:-}" ]; then
  /usr/bin/codesign --force --sign "${EXPANDED_CODE_SIGN_IDENTITY}" --timestamp=none "$DRIVER_DEST"
fi
"""

objects[idAudioDriverScriptPhase] = [
  "isa": "PBXShellScriptBuildPhase",
  "buildActionMask": "2147483647",
  "files": [] as [String],
  "inputPaths": [
    "$(PROJECT_DIR)/AudioDriver/LensBridgeAudio.c",
    "$(PROJECT_DIR)/AudioDriver/Info.plist",
  ],
  "name": "Build LensBridgeAudio HAL Driver",
  "outputPaths": [
    "$(BUILT_PRODUCTS_DIR)/$(CONTENTS_FOLDER_PATH)/Resources/LensBridgeAudio.driver/Contents/MacOS/LensBridgeAudio"
  ],
  "runOnlyForDeploymentPostprocessing": "0",
  "shellPath": "/bin/sh",
  "shellScript": audioScript,
]

func appendUnique(_ array: inout [String], _ item: String) {
  if !array.contains(item) {
    array.append(item)
  }
}

// Attach synchronized groups & phases cleanly to existing groups/targets.
if var runnerGroup = objects[idRunnerGroup] as? [String: Any],
   var children = runnerGroup["children"] as? [String]
{
  appendUnique(&children, idRunnerMediaSyncGroup)
  runnerGroup["children"] = children
  objects[idRunnerGroup] = runnerGroup
}

if var mainGroup = objects[idMainGroup] as? [String: Any],
   var children = mainGroup["children"] as? [String]
{
  appendUnique(&children, idCamExtSyncGroup)
  mainGroup["children"] = children
  objects[idMainGroup] = mainGroup
}

if var productsGroup = objects[idProductsGroup] as? [String: Any],
   var children = productsGroup["children"] as? [String]
{
  appendUnique(&children, idCamExtProductRef)
  productsGroup["children"] = children
  objects[idProductsGroup] = productsGroup
}

if var runnerTarget = objects[idRunnerTarget] as? [String: Any] {
  var syncGroups = (runnerTarget["fileSystemSynchronizedGroups"] as? [String]) ?? []
  appendUnique(&syncGroups, idRunnerMediaSyncGroup)
  runnerTarget["fileSystemSynchronizedGroups"] = syncGroups

  var deps = (runnerTarget["dependencies"] as? [String]) ?? []
  appendUnique(&deps, idCamExtDependency)
  runnerTarget["dependencies"] = deps

  var phases = (runnerTarget["buildPhases"] as? [String]) ?? []
  appendUnique(&phases, idAudioDriverScriptPhase)
  appendUnique(&phases, idEmbedSysExtCopyPhase)
  runnerTarget["buildPhases"] = phases

  objects[idRunnerTarget] = runnerTarget
}

// Update RunnerTests TEST_HOST to LensBridge.app and override Runner's default ad-hoc "-" CODE_SIGN_IDENTITY.
for cfgId in [idRunnerTestsDebug, idRunnerTestsRelease, idRunnerTestsProfile] {
  if var cfg = objects[cfgId] as? [String: Any],
     var bs = cfg["buildSettings"] as? [String: Any]
  {
    bs["TEST_HOST"] = "$(BUILT_PRODUCTS_DIR)/LensBridge.app/$(BUNDLE_EXECUTABLE_FOLDER_PATH)/LensBridge"
    bs["CODE_SIGN_IDENTITY"] = "Apple Development"
    bs["DEVELOPMENT_TEAM"] = "A94Y64M4JL"
    // Match the app's deployment target so `@testable import LensBridge` compiles.
    bs["MACOSX_DEPLOYMENT_TARGET"] = "13.0"
    cfg["buildSettings"] = bs
    objects[cfgId] = cfg
  }
}

for (objId, rawObj) in objects {
  guard var cfg = rawObj as? [String: Any],
        (cfg["isa"] as? String) == "XCBuildConfiguration",
        var bs = cfg["buildSettings"] as? [String: Any]
  else { continue }
  if (bs["ASSETCATALOG_COMPILER_APPICON_NAME"] as? String) == "AppIcon" {
    let cfgName = (cfg["name"] as? String) ?? "Debug"
    let useAutoSigning = (cfgName == "Release") || hasProvisionedSysExtProfile
    if cfgName == "Debug" {
      bs["CODE_SIGN_ENTITLEMENTS"] = debugHostEntitlements
    }
    // Builds are signed for development; notarize_release.sh re-signs with Developer ID and
    // embeds the matching Developer ID profiles.
    bs["CODE_SIGN_IDENTITY"] = "Apple Development"
    bs["CODE_SIGN_STYLE"] = useAutoSigning ? "Automatic" : "Manual"
    bs["DEVELOPMENT_TEAM"] = "A94Y64M4JL"
    bs["ENABLE_HARDENED_RUNTIME"] = "YES"
    bs["PROVISIONING_PROFILE_SPECIFIER"] = ""
    cfg["buildSettings"] = bs
    objects[objId] = cfg
  }
}

let provStyleValue = hasProvisionedSysExtProfile ? "Automatic" : "Manual"

if var proj = objects[idProjectObject] as? [String: Any] {
  var targets = (proj["targets"] as? [String]) ?? []
  appendUnique(&targets, idCamExtTarget)
  proj["targets"] = targets

  if var attrs = proj["attributes"] as? [String: Any],
     var targetAttrs = attrs["TargetAttributes"] as? [String: Any]
  {
    targetAttrs[idCamExtTarget] = [
      "CreatedOnToolsVersion": "16.0",
      "DevelopmentTeam": "A94Y64M4JL",
      "ProvisioningStyle": provStyleValue,
    ]
    if var runnerAttr = targetAttrs[idRunnerTarget] as? [String: Any] {
      runnerAttr["DevelopmentTeam"] = "A94Y64M4JL"
      runnerAttr["ProvisioningStyle"] = provStyleValue
      runnerAttr["SystemCapabilities"] = [
        "com.apple.Sandbox": ["enabled": "0"],
        "com.apple.HardenedRuntime": ["enabled": "1"],
      ]
      targetAttrs[idRunnerTarget] = runnerAttr
    }
    attrs["TargetAttributes"] = targetAttrs
    proj["attributes"] = attrs
  }
  objects[idProjectObject] = proj
}

plist["objects"] = objects

let outData = try PropertyListSerialization.data(
  fromPropertyList: plist,
  format: .xml,
  options: 0
)
try outData.write(to: pbxPath, options: .atomic)
print("[LensBridge] Successfully configured Runner.xcodeproj with Runner/Media, CameraExtension, and AudioDriver.")
