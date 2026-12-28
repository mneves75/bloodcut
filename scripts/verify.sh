#!/usr/bin/env bash
set -euo pipefail
export PATH="$HOME/.blood/bin:$PATH"
cd "$(dirname "$0")/.."
blood check src/model.blood src/objc_avf.blood src/ui_state.blood src/ui_view.blood src/main.blood
./scripts/fixtures.sh
blood test
everystate docs/model/Studio.tla
