import html from "./web/index.html";
import favicon from "./web/favicon.svg";
import windowsInstaller from "./setup.ps1";

const SCRIPT_BASE = "https://raw.githubusercontent.com/taiansu/kaisian/main";

// Hash the exact download bytes (including the UTF-8 BOM). Never re-encode a script.
let release;
async function windowsDownload(request, pathname) {
  if (request.method !== "GET" && request.method !== "HEAD") {
    return new Response(null, { status: 405, headers: { Allow: "GET, HEAD" } });
  }
  if (!release) {
    const hash = new Uint8Array(await crypto.subtle.digest("SHA-256", windowsInstaller));
    const sha256 = Array.from(hash, byte => byte.toString(16).padStart(2, "0")).join("");
    release = { filename: `kaisian-windows-${sha256.slice(0, 12)}.ps1`, sha256 };
  }
  const head = request.method === "HEAD";
  if (pathname === "/downloads/windows.json") {
    return new Response(head ? null : JSON.stringify(release), { headers: {
      "Content-Type": "application/json; charset=utf-8", "Cache-Control": "no-store",
    } });
  }
  if (pathname !== `/downloads/${release.filename}`) return new Response(null, { status: 404 });
  const view = new URL(request.url).searchParams.get("view") === "1";
  return new Response(head ? null : windowsInstaller, { headers: {
    "Content-Type": view ? "text/plain; charset=utf-8" : "application/octet-stream",
    "Content-Disposition": `${view ? "inline" : "attachment"}; filename="${release.filename}"`,
    "Content-Length": String(windowsInstaller.byteLength),
    "X-Content-Type-Options": "nosniff",
    "Content-Security-Policy": "default-src 'none'; sandbox",
    "Cache-Control": "public, max-age=31536000, immutable",
  } });
}

export default {
  fetch(request) {
    const { pathname } = new URL(request.url);

    if (pathname === "/win" || pathname === "/setup.ps1") {
      return new Response(null, { status: 410, headers: { "Cache-Control": "no-store" } });
    }
    if (pathname.startsWith("/downloads/")) return windowsDownload(request, pathname);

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
