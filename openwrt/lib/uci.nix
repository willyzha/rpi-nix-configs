{ lib }:

{
  mkOpenwrtConfig =
    {
      pkgs,
      hostName,
      targetIp,
      packages ? [ ],
      configs,
    }:
    let
      escapeUci = s: lib.replaceStrings [ "'" ] [ "'\\''" ] s;

      renderValue =
        v:
        if builtins.isBool v then
          (if v then "1" else "0")
        else if builtins.isInt v then
          toString v
        else
          escapeUci (toString v);

      renderSection =
        section:
        let
          header =
            if (section.name or null) != null then
              "config ${section.type} '${escapeUci section.name}'"
            else
              "config ${section.type}";

          optionLines = lib.mapAttrsToList (
            k: v: "\toption ${k} '${renderValue v}'"
          ) (section.options or { });

          listLines = lib.flatten (
            lib.mapAttrsToList (
              k: vs: map (v: "\tlist ${k} '${renderValue v}'") vs
            ) (section.lists or { })
          );
        in
        lib.concatStringsSep "\n" ([ header ] ++ optionLines ++ listLines);

      renderConfigFile =
        sections: (lib.concatStringsSep "\n\n" (map renderSection sections)) + "\n";

      configNames = lib.sort builtins.lessThan (builtins.attrNames configs);

      renderedFiles = lib.mapAttrs (
        name: sections: pkgs.writeText "openwrt-${name}" (renderConfigFile sections)
      ) configs;

      packagesText = lib.concatStringsSep "\n" packages + lib.optionalString (packages != [ ]) "\n";
      managedText = lib.concatStringsSep "\n" configNames + "\n";
      metaText = ''
        HOST_NAME=${hostName}
        TARGET_IP=${targetIp}
      '';
    in
    pkgs.runCommand "openwrt-config-${hostName}" { } ''
      mkdir -p "$out/etc/config"
      ${lib.concatStringsSep "\n" (
        lib.mapAttrsToList (
          name: file: ''cp "${file}" "$out/etc/config/${name}"''
        ) renderedFiles
      )}
      cat <<'EOF' > "$out/packages.txt"
      ${packagesText}EOF
      cat <<'EOF' > "$out/managed-configs.txt"
      ${managedText}EOF
      cat <<'EOF' > "$out/meta.env"
      ${metaText}EOF
    '';
}
