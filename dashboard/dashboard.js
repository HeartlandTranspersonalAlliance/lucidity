"use strict";

// The only network input is the bounded local snapshot. All labels and
// descriptions are defined here. Never display Prometheus labels or URLs.
const $ = selector => document.querySelector(selector);
const symbols = {
  grid: "M3 3h7v7H3z M14 3h7v7h-7z M3 14h7v7H3z M14 14h7v7h-7z",
  stack: "m12 3 10 5-10 5L2 8z M2 12l10 5 10-5 M2 16l10 5 10-5",
  bell: "M5 10a7 7 0 0 1 14 0q0 5 2 7H3q2-2 2-7 M10 20q2 2 4 0",
  refresh: "M4 11a8 8 0 0 1 14-5l2 3m0-5v5h-5 M20 13a8 8 0 0 1-14 5l-2-3m0 5v-5h5",
  close: "m6 6 12 12M18 6 6 18",
  arrow: "m9 6 6 6-6 6",
  check: "m5 12 5 5L20 7",
  ok: "M22 12a10 10 0 1 1-20 0 10 10 0 0 1 20 0 M7.5 12l3 3 6-6",
  warn: "M12 3 1.8 21h20.4z M12 10v4m0 3v.3",
  cpu: "M5 5h14v14H5z M9 9h6v6H9z M9 2v3m6-3v3M9 19v3m6-3v3M2 9h3m-3 6h3m14-6h3m-3 6h3",
  memory: "M2 6h20v11H2z M6 10v3m4-3v3m4-3v3m4-3v3M5 17v2m4-2v2m6-2v2m4-2v2",
  disk: "M3 14 6 5h12l3 9v5H3z M3 14h18m-4 2.5h.4m-3 0h.4",
  latency: "M2 12h5l3-9 4 18 3-9h5",
  openpost: "m3 11 18-8-7 18-3-8z M11 13 21 3",
  matrix: "M6 3H3v18h3M18 3h3v18h-3M7 16V9m0 2a2.5 2.5 0 0 1 5 0v5-5a2.5 2.5 0 0 1 5 0v5",
  apps: "M22 12a10 10 0 1 1-20 0 10 10 0 0 1 20 0 M2 12h20 M12 2q-9 10 0 20 9-10 0-20",
  ooye: "M3 7h17l-4-4m5 14H4l4 4M20 7l-4 4M4 17l4-4",
  nginx: "M3 4h18v6H3zM3 14h18v6H3zM6 7h.5M6 17h.5",
  nebula: "m12 2 8 4v6q0 6-8 10-8-4-8-10V6zM9 12l2 2 4-5",
  prometheus: "M4 20V4m0 16h17M8 15l4-6 4 3 5-8",
  relay: "M4 4h16v12H9l-5 4z M8 9h8m-8 3h5",
  backups: "M4 6a8 3 0 1 0 16 0 8 3 0 1 0-16 0v12a8 3 0 0 0 16 0V6M4 12a8 3 0 0 0 16 0",
  gitops: "M6 3a3 3 0 1 0 .1 0M6 15a3 3 0 1 0 .1 0M18 3a3 3 0 1 0 .1 0M6 9v6M18 9q0 4-10 7",
  clock: "M22 12a10 10 0 1 1-20 0 10 10 0 0 1 20 0 M12 6v6l4 2",
};
const icon = key => `<svg class="icon" aria-hidden="true" viewBox="0 0 24 24"><path d="${symbols[key]}"/></svg>`;
const services = {
  matrix: ["Matrix", "Continuwuity process and public client versions endpoint."],
  openpost: ["OpenPost", "Local OpenPost process. External login and social accounts are not tested."],
  ooye: ["Discord bridge", "Local OOYE process. Message delivery is not tested."],
  ntfy: ["ntfy", "Notification process and public health endpoint.", "bell"],
  apps: ["Apps", "Public apps homepage over HTTPS."],
  nginx: ["Nginx", "Local reverse proxy process."],
  nebula: ["Nebula", "Local private network service."],
  backups: ["Backups", "Backup timer active and last successful backup within 30 hours."],
  gitops: ["Deployment", "Deployment timer active and signed release in sync."],
  prometheus: ["Prometheus", "Local monitoring process."],
  alertmanager: ["Alertmanager", "Local alert routing process.", "bell"],
  relay: ["Matrix alerts", "Local alert relay process. Check the Alerts room for delivery."],
};
const rules = {
  TargetDown: ["Target unavailable", "A public endpoint or exporter failed for at least three minutes."],
  UnitFailed: ["Service failed", "A system service reported failure for at least two minutes."],
  ApplicationUnhealthy: ["Application check failed", "Local application health checks failed or went missing for five minutes."],
  BackupOverdue: ["Backup overdue", "No successful backup was reported in the past 30 hours."],
  DeploymentDrift: ["Deployment out of sync", "Check the release status and quarantine history."],
  LowMemory: ["Memory running low", "Less than 15% of memory is available."],
  LowDisk: ["Disk space low", "The root or data disk has less than 20% free."],
  HighCPU: ["High CPU usage", "CPU usage exceeded 85% for 15 minutes."],
  Expiry: ["Certificate expiring", "A monitored certificate expires within two weeks."],
  BackupStagingLowDisk: ["Backup space low", "Staging would leave less than 20% free. Revisit Matrix media storage on R2."],
  BackupProjectionUnavailable: ["Missing backup estimate", "Check the staging estimate collector and the data mount."],
};
const metrics = {
  cpu: ["CPU usage", "violet", "Average CPU utilization across all cores over five minutes."],
  memory: ["Memory used", "azure", "Share of total memory unavailable for new workloads."],
  disk: ["Data disk used", "teal", "Share of data disk space unavailable to ordinary users."],
  latency: ["Response time", "amber", "Mean duration of successful public HTTPS probes for Apps, Matrix and ntfy at each sample."],
};
const titles = {overview: "System overview", services: "Service health", alerts: "Alert activity"};
const format = options => new Intl.DateTimeFormat(undefined, options);
const clock = format({hour: "numeric", minute: "2-digit"});
const full = format({month: "short", day: "numeric", hour: "numeric", minute: "2-digit"});
const date = seconds => full.format(seconds * 1000);
const time = seconds => clock.format(seconds * 1000);
const real = Number.isFinite;
const mean = xs => xs.length ? xs.reduce((a, b) => a + b, 0) / xs.length : null;
const pct = v => real(v) ? v.toFixed(1) + "%" : "—";
const ago = seconds => seconds < 60 ? "Just now" : seconds < 3600
  ? Math.floor(seconds / 60) + " min ago" : Math.floor(seconds / 3600) + " hr ago";
let data, hours = 24, selection = "all", failure = "", pending = false;
const recent = xs => xs.slice(-1 - hours * 3600 / data.step);
const windowStart = () => data.generated - hours * 3600;
const incidents = () => data.alerts.filter(a => a.end === null || a.end >= windowStart());
const isStale = () => !!failure || Math.abs(Date.now() / 1000 - data.generated) > 240;
const page = () => Object.hasOwn(titles, location.hash.slice(1)) ? location.hash.slice(1) : "overview";

function values(key) {
  if (key !== "latency") return recent(data.metrics[key]);
  const probes = Object.values(data.latency).map(recent);
  return probes[0].map((_, i) => mean(probes.map(xs => xs[i]).filter(real)));
}

// Leave gaps for missing observations. Each disjoint area closes at its own endpoints.
function plot(xs, color, id, detail = false) {
  const good = xs.filter(real);
  if (!good.length) return '<div class="empty-chart">No samples</div>';
  const width = detail ? 600 : 300, height = detail ? 150 : 60;
  const lo = Math.min(...good), hi = Math.max(...good);
  const spread = Math.max(hi - lo, 1);
  const y = n => (height * (.5 - .78 * (n - (hi + lo) / 2) / spread)).toFixed(2);
  const x = i => (i * width / (xs.length - 1)).toFixed(2);
  const lines = [];
  let segment = [];
  function finish() {
    if (segment.length) {
      const path = "M" + segment.join(" L");
      lines.push(`<path d="${path} V${height} H${segment[0].split(",")[0]}Z" fill="url(#${id})"/>
        <path d="${path}${segment.length === 1 ? " h.1" : ""}" class="curve"/>`);
      segment = [];
    }
  }
  xs.forEach((n, i) => real(n) ? segment.push(x(i) + "," + y(n)) : finish());
  finish();
  return `<svg viewBox="0 0 ${width} ${height}" preserveAspectRatio="none" aria-hidden="true" class="chart ${color}">
    <defs><linearGradient id="${id}" x2="0" y2="1"><stop stop-color="currentColor" stop-opacity=".33"/>
    <stop offset="1" stop-color="currentColor" stop-opacity=".01"/></linearGradient></defs>
    ${lines.join("")}</svg>`;
}
function metricCards() {
  return '<section class="metrics" aria-label="System metrics">' + Object.entries(metrics).map(([key, [label, color]]) => {
    const xs = values(key), value = xs.at(-1), latency = key === "latency";
    return `<button class="card metric ${color}" data-detail="${key}">
      <span class="label">${icon(key)}${label}</span>
      <strong>${real(value) ? value.toFixed(latency ? 0 : 1) + "<small>" + (latency ? " ms" : "%") + "</small>" : "—"}</strong>
      ${plot(xs, color, key)}</button>`;
  }).join("") + "</section>";
}
function bars(xs, count) {
  let html = "";
  count = Math.min(count, xs.length);
  for (let n = 0; n < count; n++) {
    const i = Math.floor(xs.length * n / count);
    const group = xs.slice(i, Math.floor(xs.length * (n + 1) / count));
    const state = group.includes(0) ? "Down" : group.includes(null) ? "Unknown" : "Up";
    html += `<i class="${state}" title="${date(windowStart() + i * data.step)} · ${state}"></i>`;
  }
  return `<span class="bars" aria-hidden="true">${html}</span>`;
}
function availability(xs) {
  const avg = mean(xs.filter(real));
  if (avg === null) return "—";
  return avg === 1 ? "100%" : (100 * avg).toFixed(2) + "%";
}
function servicePanel() {
  const keys = Object.keys(services);
  const healthy = keys.filter(key => data.services[key].at(-1) === 1).length;
  const rows = keys.map(key => {
    const [label, , symbol] = services[key], xs = recent(data.services[key]), current = xs.at(-1);
    const state = current === 1 ? "Up" : current === 0 ? "Down" : "Unknown";
    return `<button class="row" data-detail="${key}">
      <span class="name">${icon(symbol || key)}${label}</span>
      <span class="state ${state}">${state}</span>${bars(xs, 52)}
      <span class="uptime">${availability(xs)}</span>${icon("arrow")}</button>`;
  }).join("");
  return `<section class="card health">
    <div class="cap"><h2>Service health</h2>
      <span class="pill ${isStale() ? "" : healthy === keys.length ? "good" : "warn"}">
      ${isStale() ? "Last snapshot" : healthy + " of " + keys.length + " healthy"}</span>
    </div>
    <div class="row labels"><span>Service</span><span>Status</span><span>Last ${hours === 1 ? "hour" : hours + " hours"}</span><span>Uptime</span></div>
    ${rows}
    <div class="key"><span class="Up">Up</span><span class="Down">Down</span><span class="Unknown">No data</span>
    <span>2 min samples</span></div></section>`;
}
function alertRow(a) {
  const resolved = a.state === "resolved";
  return `<button class="incident" data-alert="${data.alerts.indexOf(a)}">
      <span class="symbol ${resolved ? "good" : a.state === "pending" ? "warn" : "bad"}">${icon(resolved ? "ok" : "warn")}</span>
      <span><strong>${rules[a.name][0]}</strong><small>${resolved ? "Resolved" : a.state === "pending" ? "Pending" : "Firing"} · ${date(a.end || a.start)}</small></span>
      ${icon("arrow")}</button>`;
}
function alertsPanel(expanded = false) {
  const all = incidents(), active = all.filter(a => a.end === null);
  const quiet = !isStale() && data.heartbeat === true;
  const summary = active.length ? "" : `<div class="quiet ${quiet ? "good" : "warn"}">
    <span class="pulse">${icon(quiet ? "check" : "warn")}</span>
    <div><strong>${quiet ? "No active alerts" : "Alert status unknown"}</strong>
    <small>${quiet ? "Prometheus heartbeat active" : "Check the latest monitoring data"}</small></div></div>`;
  const include = a => selection === "all" || (selection === "active" ? !a.end : a.end);
  const past = all.filter(a => a.end !== null);
  const list = expanded ? all.filter(include) : past.slice(0, 3);
  return `<section class="card activity">
    <div class="cap"><h2>${expanded ? "Alert history" : "Alerts"}</h2>
    ${expanded ? `<select aria-label="Filter alerts" id="filter">${["all", "active", "resolved"].map(x =>
      `<option value="${x}" ${selection === x ? "selected" : ""}>${x[0].toUpperCase() + x.slice(1)}</option>`).join("")}</select>`
    : '<a href="#alerts">View all ' + icon("arrow") + "</a>"}</div>
    ${summary}${expanded ? "" : active.map(alertRow).join("") + '<div class="sub">Recently resolved</div>'}
    ${list.map(alertRow).join("") || '<p class="empty">No matching alerts in this time range.</p>'}
    </section>`;
}
function backupPanel() {
  const v = data.metrics.staging.at(-1);
  const fill = real(v) ? Math.max(0, Math.min(100, v)) : 0;
  const stamp = data.projection;
  return `<section class="card backup">
    <div class="cap"><h2>Backup capacity</h2>${icon("backups")}</div>
    <div class="pair">Free during staging <strong class="${v !== null && v < 20 ? "warn" : ""}">${pct(v)}</strong></div>
    <svg aria-hidden="true" viewBox="0 0 100 10" preserveAspectRatio="none">
      <rect y="2" width="100" height="6" rx="1" fill="#303546"/>
      <rect y="2" width="${fill}" height="6" rx="1" fill="${fill < 20 ? "#ffb262" : "#a897ff"}"/>
      <path d="M20 0v10" stroke="#ffc07e" stroke-width=".7"/>
    </svg>
    <div class="pair muted"><span>20% alert threshold</span><span>${real(v) ? ago(data.generated - stamp) : "Estimate unavailable"}</span></div>
    ${v !== null && v < 20 ? '<p class="warn">Review Matrix media storage on R2.</p>' : ""}
    <div class="pair last">${icon("clock")} Last backup <span>${data.backup ? date(data.backup) : "Unknown"}</span></div></section>`;
}
function render() {
  const route = page();
  document.title = titles[route] + " · Lucidity";
  $("#title").textContent = titles[route];
  for (const a of document.querySelectorAll("nav a")) {
    if (a.hash === "#" + route) a.setAttribute("aria-current", "page");
    else a.removeAttribute("aria-current");
  }
  for (const b of document.querySelectorAll("[data-hours]")) b.setAttribute("aria-pressed", +b.dataset.hours === hours);
  const warning = failure || (data && isStale() ? "Monitoring data is stale. Showing the last snapshot." : "");
  $("#message").hidden = !warning;
  $("#message").textContent = warning;
  $("#updated").textContent = data ? (warning ? "Last data " : "Updated ") + time(data.generated) : pending ? "Connecting…" : "Offline";
  $("#view").setAttribute("aria-busy", "false");
  $("#badge").hidden = true;
  if (!data) {
    if (failure) $("#view").innerHTML = '<a href="/">Reload dashboard and check sign-in</a>';
    return;
  }
  const open = incidents().filter(a => !a.end).length;
  $("#badge").textContent = open;
  $("#badge").hidden = !open || !!warning;
  const focus = document.activeElement;
  const key = focus.dataset.detail;
  $("#view").innerHTML = route === "overview" ? metricCards() +
    `<div class="columns">${servicePanel()}<aside>${alertsPanel()}${backupPanel()}</aside></div>` :
    route === "services" ? servicePanel() : alertsPanel(true);
  if (key) $(`[data-detail="${key}"]`)?.focus({preventScroll:true});
  if (focus.dataset.alert !== undefined) $(`[data-alert="${focus.dataset.alert}"]`)?.focus({preventScroll:true});
  if (focus.id === "filter") $("#filter")?.focus({preventScroll:true});
}
function detail(key, n) {
  let title, desc, body;
  const axis = `<div class="axis"><span>${time(windowStart())}</span><span>${time(data.generated)}</span></div>`;
  if (key && Object.hasOwn(services, key)) {
    [title, desc] = services[key];
    const xs = recent(data.services[key]), known = xs.filter(real);
    body = `<div class="pair">Observed uptime <strong>${availability(xs)}</strong></div>
      ${bars(xs, 72)}${axis}<p>${known.length} of ${xs.length} samples available. Missing samples are excluded from uptime.</p>`;
    if (data.latency[key]) {
      const ms = recent(data.latency[key]);
      body += `<div class="pair">Latest response <strong>${real(ms.at(-1)) ? Math.round(ms.at(-1)) + " ms" : "—"}</strong></div>
        ${plot(ms, "azure", "detailChart", true)}${axis}`;
    }
  } else if (key && Object.hasOwn(metrics, key)) {
    const [label, color, description] = metrics[key];
    title = label;
    desc = description;
    const xs = values(key), good = xs.filter(real);
    const unit = n => !real(n) ? "—" : key === "latency" ? Math.round(n) + " ms" : pct(n);
    body = `<div class="pair">Latest <strong>${unit(xs.at(-1))}</strong></div>
      ${plot(xs, color, "detailChart", true)}${axis}
      <p>Low ${unit(Math.min(...good))} &nbsp; · &nbsp; Average ${unit(mean(good))} &nbsp; · &nbsp; Peak ${unit(Math.max(...good))}</p>`;
  } else {
    const a = data.alerts[n];
    [title, desc] = rules[a.name];
    body = `<div class="pair">Status <b>${a.state}</b></div>
      <div class="pair">Priority <b>${a.severity === "critical" ? "Critical" : "Warning"}</b></div>
      <div class="pair">First observed <span>${date(a.start)}</span></div>
      ${a.end ? '<div class="pair">Resolved <span>' + date(a.end) + "</span></div>" : ""}
      <p>Checks that trigger the same rule are grouped. History covers the last 24 hours.</p>`;
  }
  $("#detail").innerHTML = `<h2 id="detailTitle">${title}</h2><p>${desc}</p>${body}
    <small>${isStale() ? "Stale snapshot" : "Snapshot"} · ${date(data.generated)}</small>`;
  $("dialog").showModal();
}
function valid(s) {
  const series = xs => Array.isArray(xs) && xs.length === 721 && xs.every(x => x === null || real(x));
  return real(s.generated) && s.step === 120 && [s.backup, s.projection].every(n => n === null || real(n)) &&
    ["cpu","memory","disk","staging"].every(k => series(s.metrics[k])) &&
    Object.keys(services).every(k => series(s.services[k])) &&
    ["apps","ntfy","matrix"].every(k => series(s.latency[k])) &&
    s.alerts.every(a => Object.hasOwn(rules, a.name) && real(a.start) && (real(a.end) || a.end === null)
      && ["pending", "resolved", "firing"].includes(a.state));
}
async function refresh() {
  if (pending) return;
  pending = true;
  $("#refresh").setAttribute("aria-busy", "true");
  try {
    const res = await fetch("/snapshot.json", {cache:"no-store", redirect:"manual", signal:AbortSignal.timeout(12000)});
    if (res.type === "opaqueredirect" || [401,403].includes(res.status)) {
      data = null;
      $("dialog").close();
      $("#detail").replaceChildren();
      failure = "Sign in again to view current data.";
    } else {
      if (!res.ok) throw Error();
      const next = await res.json();
      if (!valid(next)) throw Error();
      data = next;
      failure = "";
    }
  } catch {
    failure = data ? "Refresh failed. Showing the last snapshot." : "Monitoring data is unavailable. Try refreshing.";
  } finally {
    pending = false;
    $("#refresh").removeAttribute("aria-busy");
    render();
  }
}

for (const el of document.querySelectorAll("[data-icon]")) el.innerHTML = icon(el.dataset.icon);
$("#tz").textContent = full.resolvedOptions().timeZone.replaceAll("_", " ");
$("#refresh").addEventListener("click", refresh);
$("#range").addEventListener("click", event => {
  if (!event.target.dataset.hours) return;
  hours = +event.target.dataset.hours;
  render();
});
$("#view").addEventListener("click", event => {
  const target = event.target.closest("button[data-detail],button[data-alert]");
  if (target) detail(target.dataset.detail, target.dataset.alert);
});
$("#view").addEventListener("change", event => {
  if (event.target.id === "filter") {
    selection = event.target.value;
    render();
  }
});
window.addEventListener("hashchange", () => { $("dialog").close(); render(); window.scrollTo(0, 0); });
document.addEventListener("visibilitychange", () => { if (!document.hidden) refresh(); });
setInterval(() => { if (!document.hidden) refresh(); }, 60000);
refresh();
