# Human-reviewed disposition for every upstream Semble integration artifact.
# Hashes deliberately do not regenerate with the snapshot: a grouped package
# update must stop in CI until a reviewer decides whether each local derivative
# remains correct.
# The four agent templates hold only frontmatter and a `{body}` slot; upstream
# fills that slot from `body_cli.md` or `body_mcp.md`, so both bodies are pinned
# too.
# All derivatives adopt 0.6.0's multi-repository guidance, resolve result labels,
# and allow verification and search refinement instead of upstream's search bans.
{
  mcpSurface = {
    disposition = "The MCP-backed agent prompt uses both Semble 0.6.0 tools, scalar or list repo inputs, and the per-call content selector. It preserves labeled paths for related searches and permits search refinement and caller verification. Complete descriptions and schemas are snapshotted; this projection records tool and argument names.";
    reviewedTools = {
      find_related = {
        arguments = ["content" "file_path" "line" "max_snippet_lines" "repo" "top_k"];
        required = ["file_path" "line" "repo"];
      };
      search = {
        arguments = ["content" "max_snippet_lines" "query" "repo" "top_k"];
        required = ["query" "repo"];
      };
    };
  };
  templates = {
    "body_cli.md" = {
      disposition = "Upstream's CLI guidance: search examples, the uvx fallback, and a workflow that bans re-searching. The local CLI prompt keeps the same commands, drops the uvx fallback and the search bans, and adds result verification and multi-repository label handling. Nothing in this body needs adopting.";
      reviewedHash = "1dfe269c05a416f2d30c618f3f3aa1bfbc4f0d32522992b1100e9cdde6c579e3";
    };
    "body_mcp.md" = {
      disposition = "Upstream's MCP guidance: the two tools with their arguments, a CLI and uvx fallback, and a workflow that bans re-searching. The local MCP prompt names the same tools and arguments, returns candidates to the caller instead of falling back to the CLI, and drops the search bans. Nothing in this body needs adopting.";
      reviewedHash = "1fc3fe21e360f12e21d52f8d7999bcf558b89c3fc6ff6a74e674f97c2828d037";
    };
    "claude.md" = {
      disposition = "Its installer-only `mcp-tools:` line lists both Semble tools plus Read and Bash; when the MCP server is configured, upstream renders that list as `tools:` and drops the line. semanticAgent keeps the same split: the CLI interface keeps the Bash/Read restriction, and the MCP interface deliberately restricts the agent to Semble's two tools.";
      reviewedHash = "e01f44b8a2ef89d17f126d1ae28c9b166a15e2bf286dddbb8f1fbf377a47d416";
    };
    "codex.toml" = {
      disposition = "Its `developer_instructions` holds only the body. semanticAgent lowers the shared fields and its own CLI or MCP prompt to Codex TOML and deliberately omits the unsupported tools field.";
      reviewedHash = "9e89a70a6e9f8c1f75886ab1e2d7396b9dbc95029bd77576eb6bf2567b9b3e96";
    };
    "copilot.md" = {
      disposition = "It has no `mcp-tools:` line, so upstream's MCP render keeps Bash/Read. This repository delivers no Copilot agent; the template is pinned so a change still stops for review.";
      reviewedHash = "692ea660d96b0292e7528fb39b62b19b83965c7ebe9a843e2d4f464e4ffb9583";
    };
    "kiro.md" = {
      disposition = "It has no `mcp-tools:` line, so upstream's MCP render keeps shell/read. kiroAgent keeps Kiro's native shell/read restriction with the local CLI prompt, and its MCP interface uses `@semble`.";
      reviewedHash = "4473bd2c3552d3d96be6966ebdb525686caddff0fd559995834a52294f6c465c";
    };
  };
}
