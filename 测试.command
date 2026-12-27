#!/bin/zsh
set -euo pipefail
cd "${0:A:h}"
temp="$(mktemp -d "${TMPDIR:-/tmp}/SweeperTests.XXXXXXXX")"
flags=(-module-cache-path "${TMPDIR:-/tmp}/SwiftGlassCheck" -warnings-as-errors -O -swift-version 5 -target "$(uname -m)-apple-macosx26.0")
swiftc "${flags[@]}" -typecheck Sources/*/*.swift
swiftc "${flags[@]}" Sources/Pet/PetMotion.swift Tests/Pet/*.swift -o "$temp/Pet"
"$temp/Pet"
swiftc "${flags[@]}" Sources/Pet/NoticeGlass.swift Tests/Glass/NoticeTests.swift -o "$temp/Notice"
"$temp/Notice"
swiftc "${flags[@]}" -D ARTWORK_TESTS Sources/Scan/ArtworkIndex.swift Tests/Artwork/ArtworkTests.swift -o "$temp/Artwork"
"$temp/Artwork"
swiftc "${flags[@]}" Sources/Scan/*.swift Sources/App/InspectorIndex.swift Tests/Inspector/InspectorTests.swift -o "$temp/Inspector"
"$temp/Inspector"
swiftc "${flags[@]}" -D SCAN_TESTS Sources/Scan/*.swift Tests/Scan/*.swift -o "$temp/Scan"
"$temp/Scan" --bulk
swiftc "${flags[@]}" -D RECOVERY_TESTS Sources/Scan/*.swift Sources/Recovery/*.swift Tests/Recovery/*.swift -o "$temp/Recovery"
"$temp/Recovery"
swiftc "${flags[@]}" -D MANIFEST_TESTS Sources/Scan/*.swift Tests/Scan/ManifestTests.swift -o "$temp/Manifest"
"$temp/Manifest"
swiftc "${flags[@]}" -D PROJECT_REMOVAL_TESTS Sources/Scan/*.swift Sources/Recovery/*.swift Tests/Recovery/ProjectRemovalTests.swift -o "$temp/Removal"
"$temp/Removal"
swiftc "${flags[@]}" -D RETENTION_TESTS Sources/{Scan,Recovery}/*.swift Tests/Retention/*.swift -o "$temp/Retention"
"$temp/Retention"
swiftc "${flags[@]}" -D DESIGN_CACHE_TESTS Sources/App/{Motion,Typeface,GlassControls}.swift Sources/DesignCache/*.swift Tests/DesignCache/*.swift -o "$temp/Cache"
"$temp/Cache"
sources=(Sources/App/{Workspace,Inventory,Locations,Motion,GlassControls,Navigation,Typeface,Artwork,RecoveryHistory}.swift Sources/App/ProjectTable*.swift Sources/{Growth,Orders,DesignCache,Pet,Scan,Recovery,Registry,Integration}/*.swift)
swiftc "${flags[@]}" "${sources[@]}" Tests/Integration/*.swift -o "$temp/Flow"
"$temp/Flow"
swiftc "${flags[@]}" -D CHAT_TESTS -D PROJECT_REMOVAL_TESTS -D RETENTION_TESTS "${sources[@]}" Tests/Chat/*.swift -o "$temp/Chat"
"$temp/Chat"
swiftc "${flags[@]}" -D ORDER_TESTS "${sources[@]}" Tests/Features/*.swift -o "$temp/Orders"
"$temp/Orders"
/usr/bin/python3 -E -s -S -B -m unittest discover -s Tests/Bridge
/usr/bin/python3 -E -s -S -B -m unittest discover -s Tests/Hooks
python3 -I -B Tests/Registration/Clients.py
swiftc "${flags[@]}" -D REGISTRY_TESTS "${sources[@]}" Tests/Registration/Integration.swift -o "$temp/Registry"
"$temp/Registry"
swiftc "${flags[@]}" -D NAVIGATION_TESTS "${sources[@]}" Tests/Navigation/*.swift -o "$temp/Navigation"
"$temp/Navigation"
