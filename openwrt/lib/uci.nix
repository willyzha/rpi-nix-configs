{ lib }:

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
    assert lib.assertMsg (
      builtins.isString (section.type or null) && section.type != ""
    ) "uci: every section must define a non-empty string 'type'";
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

  mkHost =
    {
      name,
      ip,
      mac,
      dns ? null,
      leasetime ? null,
      extraOptions ? { },
    }:
    {
      type = "host";
      options = {
        inherit name ip;
      }
      // lib.optionalAttrs (dns != null) { inherit dns; }
      // lib.optionalAttrs (leasetime != null) { inherit leasetime; }
      // lib.optionalAttrs (builtins.isString mac) { inherit mac; }
      // extraOptions;
    }
    // lib.optionalAttrs (builtins.isList mac) {
      lists = { inherit mac; };
    };

  mkTypedSection =
    type: args:
    let
      lists = args.lists or { };
      uciName = args.uciName or null;
      options = removeAttrs args [
        "lists"
        "uciName"
      ];
    in
    {
      inherit type options;
    }
    // lib.optionalAttrs (uciName != null) { name = uciName; }
    // lib.optionalAttrs (lists != { }) { inherit lists; };
in
{
  inherit mkHost;
  mkRule = mkTypedSection "rule";
  mkRedirect = mkTypedSection "redirect";

  mkOpenwrtConfig =
    {
      pkgs,
      hostName,
      targetIp,
      packages ? [ ],
      configs,
    }:
    assert lib.assertMsg (
      builtins.isString hostName && hostName != ""
    ) "uci.mkOpenwrtConfig: hostName must be a non-empty string";
    assert lib.assertMsg (
      builtins.isString targetIp && targetIp != ""
    ) "uci.mkOpenwrtConfig: targetIp must be a non-empty string";
    let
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

      packagesFile = pkgs.writeText "openwrt-packages-${hostName}" packagesText;
      managedFile = pkgs.writeText "openwrt-managed-${hostName}" managedText;
      metaFile = pkgs.writeText "openwrt-meta-${hostName}.env" metaText;
    in
    pkgs.runCommand "openwrt-config-${hostName}"
      {
        passthru = {
          inherit
            hostName
            targetIp
            packages
            configs
            ;
        };
      }
      ''
        mkdir -p "$out/etc/config"
        ${lib.concatStringsSep "\n" (
          lib.mapAttrsToList (
            name: file: ''cp "${file}" "$out/etc/config/${name}"''
          ) renderedFiles
        )}
        cp "${packagesFile}" "$out/packages.txt"
        cp "${managedFile}" "$out/managed-configs.txt"
        cp "${metaFile}" "$out/meta.env"
      '';
}
