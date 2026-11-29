{
  claims = [["ai" "generic" "mitmproxy"]];
  overlay = final: _prev: {
    ai.generic.mitmproxy = final.mitmproxy;
  };
}
