{repoPath, ...}: {
  documentation.mcpServerMeta.mcp-grafana = {
    description = "Grafana dashboards, queries and alerting";
    credentials = "Required";
  };
  update.targets.mcp-grafana = {flags = ["--use-update-script" "--override-filename" (repoPath ./packages/ai/mcpServers/mcp-grafana/package.nix)];};
}
