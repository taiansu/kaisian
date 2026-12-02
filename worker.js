import html from "./web/index.html";
import favicon from "./web/favicon.svg";

const SCRIPT_BASE = "https://raw.githubusercontent.com/taiansu/kaisian/main";

export default {
  fetch(request) {
    const { pathname } = new URL(request.url);

    // PowerShell's irm cannot be told apart by Accept, so Windows uses a path.
    if (pathname === "/win") {
      return Response.redirect(`${SCRIPT_BASE}/setup.ps1`, 302);
    }

    if (pathname === "/favicon.svg" || pathname === "/favicon.ico") {
      return new Response(favicon, {
        headers: { "Content-Type": "image/svg+xml; charset=utf-8" },
      });
    }

    if ((request.headers.get("Accept") || "").includes("text/html")) {
      return new Response(html, {
        headers: { "Content-Type": "text/html; charset=utf-8" },
      });
    }

    return Response.redirect(`${SCRIPT_BASE}/setup.sh`, 302);
  },
};
