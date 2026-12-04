import html from "./web/index.html";
import favicon from "./web/favicon.svg";
import installer from "./setup.sh";
import fixture from "./web/fixtures/manifest.json";

const pages = new Set(["/macos", "/ubuntu", "/windows"]);
const legacy = new Map([["mac", "/macos"], ["macos", "/macos"], ["windows", "/windows"], ["ubuntu", "/ubuntu"]]);
let installerSha256;

export default {
  async fetch(request, env = {}) {
    const url = new URL(request.url);
    const { pathname } = url;
    const head = request.method === "HEAD";
    const send = (body, type, status = 200, headers = {}) =>
      new Response(head ? null : body, { status, headers: { "Content-Type": type, "X-Content-Type-Options": "nosniff", ...headers } });
    if (!head && request.method !== "GET") return new Response(null, { status: 405, headers: { Allow: "GET, HEAD" } });

    if (pathname === "/win" || pathname === "/setup.ps1" || pathname.startsWith("/downloads/")) {
      return send("The Windows installer is retired. Open /windows in a browser.\n", "text/plain; charset=utf-8", 410);
    }
    if (pathname === "/") {
      const oldPage = legacy.get(url.searchParams.get("platform"));
      if (!oldPage && !(request.headers.get("Accept") || "").includes("text/html")) {
        return send(installer, "text/plain; charset=utf-8", 200, { Vary: "Accept" });
      }
      const ua = request.headers.get("User-Agent") || "";
      const page = oldPage || (/Windows/i.test(ua) ? "/windows" : /Linux/i.test(ua) && !/Android/i.test(ua) ? "/ubuntu" : "/macos");
      url.searchParams.delete("platform");
      return new Response(null, { status: 302, headers: { Location: page + url.search, Vary: "Accept, User-Agent", "Cache-Control": "no-store" } });
    }
    if (pathname === "/setup.sh") return send(installer, "text/plain; charset=utf-8", 200, { "Cache-Control": "no-cache" });
    if (pathname === "/fixtures/manifest.json") return send(JSON.stringify(fixture), "application/json; charset=utf-8");

    if (pathname === "/favicon.svg" || pathname === "/favicon.ico") {
      return send(favicon, "image/svg+xml");
    }

    if (pathname.endsWith("/") && pages.has(pathname.slice(0, -1))) {
      return new Response(null, { status: 308, headers: { Location: pathname.slice(0, -1) + url.search } });
    }
    if (!pages.has(pathname)) return send("Not found\n", "text/plain", 404);

    // Test deployments must use the same dotfiles ref for the catalog and installer.
    const ref = env.KAISIAN_DOTFILES_REF;
    if (ref && !/^[0-9a-f]{40}$/.test(ref)) return send("Invalid dotfiles revision\n", "text/plain", 500);
    if (!installerSha256) {
      const digest = await crypto.subtle.digest("SHA-256", new TextEncoder().encode(installer));
      installerSha256 = Array.from(new Uint8Array(digest), byte => byte.toString(16).padStart(2, "0")).join("");
    }
    const verifiedPage = html.replace("__KAISIAN_SETUP_SHA256__", installerSha256);
    const page = ref ? verifiedPage.replace("<head>", `<head><meta name="kaisian-dotfiles-ref" content="${ref}">`) : verifiedPage;
    return send(page, "text/html; charset=utf-8", 200, { "Cache-Control": "no-cache" });
  },
};
