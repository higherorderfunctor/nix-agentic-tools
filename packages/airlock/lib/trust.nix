# Clients receive only the published certificate. The jail hides the signer
# directory; a client outside the jail, running as the service user, can read the key.
{
  lib,
  pkgs,
}: instance: let
  inherit (instance.settings.interception) base;
  name = instance.settings.interception.instance;
  public = lib.escapeShellArg "${base}/public-${name}.pem";
  signer = lib.escapeShellArg "${base}/runtime/${name}";
  bundleDir = "claude-airlock";
  bin = "${pkgs.coreutils}/bin";
  strictApplication = import ../../../lib/strict-shell-application.nix;
in {
  # ca init supplies $certificate after validating the service's private state.
  # Export one X.509 certificate, not the contents of an arbitrary PEM file.
  publish = ''
    tmp="$(${bin}/mktemp -- ${public}.XXXXXX)"
    trap '${bin}/rm -f -- "$tmp"' EXIT
    ${lib.getExe pkgs.openssl} x509 -in "$certificate" -out "$tmp"
    ${bin}/mv -fT -- "$tmp" ${public}
    trap - EXIT
  '';
  helper = strictApplication pkgs {
    name = "airlock-${name}-trust";
    passthru.clearInherited = ''
      if [[ -n "''${XDG_RUNTIME_DIR:-}" && -n "''${NODE_EXTRA_CA_CERTS:-}" ]]; then
        inheritedDir="$(${bin}/dirname -- "$NODE_EXTRA_CA_CERTS")"
        inheritedDir="$(${bin}/realpath -m -- "$inheritedDir")"
        managedDir="$(${bin}/realpath -m -- "$XDG_RUNTIME_DIR/${bundleDir}")"
        if [[ "$inheritedDir" == "$managedDir" ]]; then unset NODE_EXTRA_CA_CERTS; fi
      fi
    '';
    passthru.jailPermissions = c: [
      (c.add-runtime ''
        signer="$(${bin}/realpath -e -- ${signer})"
        if [[ ! -f "$signer/ca.key" || -L "$signer/ca.key" ]]; then
          printf 'Missing or invalid Airlock signer; refusing jailed launch.\n' >&2
          exit 1
        fi
        RUNTIME_ARGS+=(--tmpfs "$signer")
      '')
    ];
    text = ''
      ca=${public}
      if [[ ! -s "$ca" || -L "$ca" ]]; then
        printf 'No published Airlock CA at %s; start the selected service first.\n' "$ca" >&2
        exit 1
      fi
      private_dir() {
        [[ "$1" == /* && -d "$1" && ! -L "$1" && -O "$1" && "$(${bin}/stat -c %a -- "$1")" == 700 ]]
      }
      runtime="''${XDG_RUNTIME_DIR:?Airlock trust requires a private client runtime directory}"
      if ! private_dir "$runtime"; then
        printf 'Unsafe client runtime directory: %s\n' "$runtime" >&2
        exit 1
      fi
      directory="$runtime/${bundleDir}"
      umask 077
      ${bin}/mkdir -p -- "$directory"
      if ! private_dir "$directory"; then
        printf 'Unsafe client bundle directory: %s\n' "$directory" >&2
        exit 1
      fi
      bundle="$(${bin}/mktemp -- "$directory/.bundle.XXXXXX")"
      trap '${bin}/rm -f -- "$bundle"' EXIT
      if [[ -n "$1" ]]; then
        ${bin}/cat -- "$1" >"$bundle"
        printf '\n' >>"$bundle"
      fi
      ${bin}/cat -- "$ca" >>"$bundle"
      digest="$(${bin}/sha256sum <"$bundle")"
      target="$directory/''${digest%% *}.pem"
      if [[ ! -f "$target" || -L "$target" || ! -O "$target" || "$(${bin}/stat -c %a -- "$target")" != 600 ]] || ! ${pkgs.diffutils}/bin/cmp -s -- "$bundle" "$target"; then
        if [[ ! -L "$target" && -d "$target" ]]; then
          ${bin}/rmdir -- "$target"
        fi
        ${bin}/mv -fT -- "$bundle" "$target"
      fi
      printf '%s\n' "$target"
    '';
  };
}
