#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p .build
sources=(main.swift GeminiAX.swift GeminiMenu.swift JevReview.swift ApprovalRules.swift LocalScriptRunner.swift)
for source in "${sources[@]}"; do
    if [[ ! -x .build/gemini-ax || "$source" -nt .build/gemini-ax ]]; then
        xcrun swiftc -module-cache-path .build/module-cache "${sources[@]}" -o .build/gemini-ax
        break
    fi
done
exec .build/gemini-ax "$@"
