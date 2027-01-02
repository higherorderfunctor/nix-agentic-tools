# The option names come from wrapper selection; this owns only their diagnostic.
{lib}: names: "ai.kiro.cli.package is null, so these settings are inert (they need the managed Kiro wrapper; the system binary runs without them): ${lib.concatStringsSep ", " names}. Unset them or set ai.kiro.cli.package."
