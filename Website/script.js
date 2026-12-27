const menuButton = document.querySelector(".menu-toggle");
const menu = document.querySelector("#nav-links");
const toast = document.querySelector(".toast");
const themeButton = document.querySelector(".theme-toggle");

if (["localhost", "127.0.0.1"].includes(location.hostname)) {
  document.querySelectorAll('a[href="https://forum.aether-os.lol/"]').forEach((link) => {
    link.href = "http://127.0.0.1:8081/";
    link.removeAttribute("target");
  });
}

function setTheme(theme, persist = true) {
  const dark = theme === "dark";
  document.documentElement.dataset.theme = dark ? "dark" : "light";
  if (themeButton) {
    themeButton.setAttribute("aria-pressed", String(dark));
    themeButton.setAttribute("aria-label", dark ? "Switch to light theme" : "Switch to dark theme");
    const icon = themeButton.querySelector(".theme-icon");
    const label = themeButton.querySelector(".theme-label");
    if (icon) icon.textContent = dark ? "☀" : "☾";
    if (label) label.textContent = dark ? "Light" : "Dark";
  }
  document.querySelector('meta[name="theme-color"]')?.setAttribute("content", dark ? "#11151d" : "#f7f8fb");
  if (persist) {
    try { localStorage.setItem("aether-theme", dark ? "dark" : "light"); } catch { /* Theme still works for this visit. */ }
    try {
      const sharedDomain = location.hostname === "aether-os.lol" || location.hostname.endsWith(".aether-os.lol");
      const attributes = `Max-Age=31536000; Path=/; SameSite=Lax${sharedDomain ? "; Domain=.aether-os.lol" : ""}${location.protocol === "https:" ? "; Secure" : ""}`;
      document.cookie = `aether-theme=${dark ? "dark" : "light"}; ${attributes}`;
    } catch { /* Local storage remains the primary saved preference. */ }
  }
}

setTheme(document.documentElement.dataset.theme || "light");
themeButton?.addEventListener("click", () => {
  const next = document.documentElement.dataset.theme === "dark" ? "light" : "dark";
  setTheme(next);
});

const previewClock = document.querySelector(".preview-clock");
function updatePreviewClock() {
  if (!previewClock) return;
  const now = new Date();
  const time = new Intl.DateTimeFormat("en-US", { hour: "numeric", minute: "2-digit" }).format(now);
  const date = new Intl.DateTimeFormat("en-US", { month: "short", day: "numeric" }).format(now);
  previewClock.textContent = `${time} · ${date}`;
}
updatePreviewClock();
window.setInterval(updatePreviewClock, 30_000);

menuButton?.addEventListener("click", () => {
  const expanded = menuButton.getAttribute("aria-expanded") === "true";
  menuButton.setAttribute("aria-expanded", String(!expanded));
  menuButton.setAttribute("aria-label", expanded ? "Open navigation" : "Close navigation");
  menu?.classList.toggle("open", !expanded);
});

menu?.querySelectorAll("a").forEach((link) => {
  link.addEventListener("click", () => {
    menu.classList.remove("open");
    menuButton?.setAttribute("aria-expanded", "false");
    menuButton?.setAttribute("aria-label", "Open navigation");
  });
});

let toastTimer;
function showToast(message) {
  if (!toast) return;
  toast.textContent = message;
  toast.classList.add("show");
  clearTimeout(toastTimer);
  toastTimer = setTimeout(() => toast.classList.remove("show"), 1900);
}

async function copyText(value) {
  try {
    await navigator.clipboard.writeText(value);
  } catch {
    const field = document.createElement("textarea");
    field.value = value;
    field.style.position = "fixed";
    field.style.opacity = "0";
    document.body.append(field);
    field.select();
    document.execCommand("copy");
    field.remove();
  }
}

document.querySelectorAll("[data-copy]").forEach((button) => {
  button.addEventListener("click", async () => {
    await copyText(button.dataset.copy || "");
    const oldText = button.textContent;
    button.textContent = "Copied";
    showToast("Command copied to clipboard");
    setTimeout(() => { button.textContent = oldText; }, 1500);
  });
});
