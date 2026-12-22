// Applies the saved theme before the page paints (app.js is deferred and owns the toggle).
"use strict";
try {
  const t = localStorage.getItem("ap-theme");
  if (t === "dark" || t === "light") document.documentElement.dataset.theme = t;
} catch (e) { /* storage blocked: follow the system setting */ }
