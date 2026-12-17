# Sourced by the app and DMG builders. The public update feed can lag behind
# this checkout. Only version tags should override the local build number.
if [ -n "${TALKTY_VERSION:-}" ]; then
    VERSION="$TALKTY_VERSION"
elif TAG="$(git describe --tags --exact-match --match 'v[0-9]*' 2>/dev/null)" && [ -n "$TAG" ]; then
    VERSION="${TAG#v}"
else
    VERSION="2.0.1"
fi
