#!/usr/bin/env bash
# Signs Galaxy's artifacts as bin/package does, over ReleaseKit's sign.sh
# (vendor/ReleaseKit), which says how: sign-app.sh op|adhoc <artifact>...
# With op, the key comes through A+'s signing route when it is installed
# (bin/lib/signing-env.sh), or from 1Password at this machine.
set -euo pipefail

RK_ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
# shellcheck source-path=SCRIPTDIR source=app.sh
. "$RK_ROOT/bin/lib/app.sh"
if [[ "${1:-}" == op ]]; then gx_signing_load_route || true; fi
# shellcheck source-path=SCRIPTDIR source=../../vendor/ReleaseKit/scripts/sign.sh
. "$RK_ROOT/vendor/ReleaseKit/scripts/sign.sh"
rk_sign "$@"
