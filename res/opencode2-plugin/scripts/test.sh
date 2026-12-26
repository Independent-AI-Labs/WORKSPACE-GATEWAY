#!/bin/bash
set -euo pipefail
cd "$PWD"
node --test tests/*.test.mjs
