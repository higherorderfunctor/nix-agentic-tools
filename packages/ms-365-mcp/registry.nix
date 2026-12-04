{repoPath, ...}: {
  documentation.mcpServerMeta.ms-365-mcp = {
    description = "Microsoft 365 mail, calendar and files through Microsoft Graph";
    credentials = "Required";
  };
  update.targets.ms-365-mcp = {
    flags = [
      "--use-update-script"
      "--override-filename"
      (repoPath ./packages/ai/mcpServers/ms-365-mcp/package.nix)
    ];
  };
}
