#!/usr/bin/env bash
#
# Builds one Java yolk image (running java/log4shell/verify.sh inside BuildKit via a read-only bind
# mount) and runs container-level smoke tests: entrypoint startup, ModLauncher legacy fallback (when
# /opt/java/legacy is present), PID 1 SIGTERM exit 143, and zero leaked build/test files in image
# layers.
#
# Usage: .buildkite/scripts/test-java.sh <tag>   (e.g. 8, 8j9, 11, 11j9)
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$ROOT"

TAG="${1:-}"
if [ -z "$TAG" ] || [ ! -f "java/${TAG}/Dockerfile" ]; then
    echo "Usage: $0 <java-tag> (e.g. 8, 8j9, 11, 11j9)" >&2
    exit 2
fi

RUN_ID="${BUILDKITE_JOB_ID:-local-$$}"
SAFE_ID="$(printf '%s' "$RUN_ID" | tr -cd 'a-zA-Z0-9' | tr 'A-Z' 'a-z')"
IMAGE="yolks-ci:java_${TAG}-${SAFE_ID}"
SIG_CONTAINER="yolks-ci-sig-${TAG}-${SAFE_ID}"
TMP_DIR="$(mktemp -d "$ROOT/.ci-tmp-${TAG}-${SAFE_ID}.XXXXXX")"

cleanup() {
    docker rm -f "$SIG_CONTAINER" >/dev/null 2>&1 || true
    docker rmi -f "$IMAGE" >/dev/null 2>&1 || true
    rm -rf "$TMP_DIR"
}
trap cleanup EXIT

echo "--- :mag: Syntax check"
for script in java/entrypoint.sh java/log4shell/patch.sh java/log4shell/verify.sh .buildkite/scripts/test-java.sh; do
    bash -n "$script"
done

echo "--- :docker: Build java_${TAG} (runs BuildKit verify.sh suite)"
# --load because Buildkite hosted agents use a remote BuildKit driver, which
# otherwise leaves the image in its cache instead of the local engine.
DOCKER_BUILDKIT=1 docker build --load --progress plain \
    -f "java/${TAG}/Dockerfile" \
    -t "$IMAGE" \
    ./java

echo "--- :package: Verify zero test/source files leaked into saved image layers"
mkdir -p "$TMP_DIR/save"
docker save "$IMAGE" | tar -xf - -C "$TMP_DIR/save"
[ -f "$TMP_DIR/save/manifest.json" ] || { echo "ERROR: manifest.json missing from docker save output" >&2; exit 1; }
if command -v jq >/dev/null 2>&1; then
    mapfile -t layers < <(jq -r '.[0].Layers[]' "$TMP_DIR/save/manifest.json")
elif command -v python3 >/dev/null 2>&1; then
    mapfile -t layers < <(python3 -c 'import json, sys; print("\n".join(json.load(open(sys.argv[1]))[0]["Layers"]))' "$TMP_DIR/save/manifest.json")
else
    echo "ERROR: jq or python3 is required to parse docker save manifest.json" >&2
    exit 1
fi
[ "${#layers[@]}" -gt 0 ] || { echo "ERROR: no layers listed in manifest.json" >&2; exit 1; }

leaked=0
agent_found=0
leak_re='(^|/)tmp/log4shell|(^|/)(verify\.sh|patch\.sh|Agent\.java|Agent\.class|JndiLookup\.java|JndiLookup\.class|JndiLookup\.bin|LogEvent\.java|LogEvent\.class|Verify\.java|Verify\.class|DummyLoader\.java|DummyLoader\.class|CheckModules\.java|CheckModules\.class|test\.jsa|test\.fifo|clean\.args|backslash\.args|scl\.args)$'
for rel in "${layers[@]}"; do
    layer="$TMP_DIR/save/$rel"
    [ -f "$layer" ] || { echo "ERROR: listed layer missing: $rel" >&2; exit 1; }
    entries="$(tar -tf "$layer")" || { echo "ERROR: failed to read layer tar: $rel" >&2; exit 1; }
    if grep -E '(^|/)opt/log4shell/agent\.jar$' <<< "$entries" >/dev/null; then
        agent_found=1
    fi
    if grep -E '(^|/)opt/log4shell/' <<< "$entries" | grep -vE '(^|/)opt/log4shell/?$|(^|/)opt/log4shell/agent\.jar$' >/dev/null; then
        echo "ERROR: unexpected file under /opt/log4shell in layer $rel" >&2
        leaked=1
    fi
    if grep -E "$leak_re" <<< "$entries"; then
        leaked=1
    fi
done
[ "$agent_found" -eq 1 ] || { echo "ERROR: /opt/log4shell/agent.jar missing from image layers" >&2; exit 1; }
[ "$leaked" -eq 0 ] || { echo "ERROR: build/test files leaked into image layers" >&2; exit 1; }
rm -rf "$TMP_DIR/save"

echo "--- :test_tube: Entrypoint startup & ModLauncher legacy fallback check"
mkdir -p "$TMP_DIR/smoke"
cat > "$TMP_DIR/smoke/Smoke.java" <<'EOF'
public class Smoke {
    public static void main(String[] args) throws Exception {
        System.out.println("ACTIVE=" + System.getProperty("log4shell.agent.active"));
        System.out.println("TSD=" + System.getProperty("com.sun.jndi.ldap.object.trustSerialData"));
        System.out.println("ENV_NOLOOKUPS=" + System.getenv("LOG4J_FORMAT_MSG_NO_LOOKUPS"));
        System.out.println("JAVA_HOME=" + System.getProperty("java.home"));
        if (args.length > 0 && "--sleep".equals(args[0])) {
            System.out.println("READY_PID1");
            System.out.flush();
            Thread.sleep(60000);
        }
    }
}
EOF
chmod 755 "$TMP_DIR" "$TMP_DIR/smoke"
chmod 644 "$TMP_DIR/smoke/Smoke.java"

# Compile Smoke.java using the built image (matches target JDK)
docker run --rm --network none -u 0 -v "$TMP_DIR/smoke:/smoke" --entrypoint /bin/bash "$IMAGE" -c \
    "javac -source 8 -target 8 -Xlint:-options /smoke/Smoke.java && chmod 644 /smoke/Smoke.class"

out="$(docker run --rm --network none -v "$TMP_DIR/smoke:/smoke:ro" -e "STARTUP=java -cp /smoke Smoke" "$IMAGE" 2>&1)"
printf '%s\n' "$out"
grep -E '^ACTIVE=true$' <<< "$out" >/dev/null
grep -E '^TSD=null$' <<< "$out" >/dev/null
grep -E '^ENV_NOLOOKUPS=true$' <<< "$out" >/dev/null

case "$TAG" in
    8|11)
        mkdir -p "$TMP_DIR/legacy/libraries/cpw/mods/modlauncher/8.0.9"
        chmod -R a+rX "$TMP_DIR/legacy"
        out_leg="$(docker run --rm --network none \
            -v "$TMP_DIR/smoke:/smoke:ro" \
            -v "$TMP_DIR/legacy:/home/container:ro" \
            -e "STARTUP=java -cp /smoke Smoke" \
            "$IMAGE" 2>&1)"
        printf '%s\n' "$out_leg"
        grep -F 'using legacy Java for Forge compatibility' <<< "$out_leg" >/dev/null
        grep -E '^ACTIVE=true$' <<< "$out_leg" >/dev/null
        grep -E '^TSD=false$' <<< "$out_leg" >/dev/null
        grep -E '^JAVA_HOME=/opt/java/legacy' <<< "$out_leg" >/dev/null
        ;;
esac

echo "--- :stopwatch: PID 1 + SIGTERM clean shutdown (exit 143)"
docker run -d --name "$SIG_CONTAINER" --network none \
    -v "$TMP_DIR/smoke:/smoke:ro" \
    -e "STARTUP=java -cp /smoke Smoke --sleep" \
    "$IMAGE" >/dev/null

ready=0
for _ in $(seq 1 60); do
    logs="$(docker logs "$SIG_CONTAINER" 2>&1)"
    if grep -E '^READY_PID1$' <<< "$logs" >/dev/null; then
        ready=1
        break
    fi
    sleep 0.25
done
[ "$ready" -eq 1 ] || { docker logs "$SIG_CONTAINER" >&2; echo "ERROR: container did not become ready" >&2; exit 1; }

pid1="$(docker exec "$SIG_CONTAINER" cat /proc/1/comm)"
[ "$pid1" = "java.real" ] || { echo "ERROR: expected PID 1 java.real, got $pid1" >&2; exit 1; }

docker kill -s SIGTERM "$SIG_CONTAINER" >/dev/null
rc="$(docker wait "$SIG_CONTAINER")"
[ "$rc" = "143" ] || { echo "ERROR: expected exit 143 on SIGTERM, got $rc" >&2; exit 1; }

echo "PASS: java_${TAG} build, BuildKit verify.sh, layer check, entrypoint, and SIGTERM checks passed."
