#!/usr/bin/env node
/**
 * Proves the benchmark-line assertions in tests/test_app.js can go red.
 *
 * The bug this guards against was not a wrong number -- it was a line that
 * silently was not drawn, on exactly the three Universes that do not contain
 * SPY, while the caption under the chart kept promising it. Nothing on screen
 * said anything was missing, which is why a test that has only ever been seen
 * passing would not be worth much here.
 *
 * Mechanics copied from tests/mutate_rotation.js: the mutated page is written
 * to a temp folder and the real suite runs against it through QD_HTML.
 *
 *   node tests/mutate_benchmark.js
 */
const fs = require("fs");
const path = require("path");
const os = require("os");
const { execFileSync } = require("child_process");

const ROOT = path.resolve(__dirname, "..");
const COPY = ["index.html", "app.js", "assets", "vendor"];

const dir = fs.mkdtempSync(path.join(os.tmpdir(), "qd-mutate-bench-"));
process.on("exit", () => fs.rmSync(dir, { recursive: true, force: true }));

const at = (f) => path.join(dir, f);
const read = (f) => fs.readFileSync(at(f), "utf8");
const write = (f, s) => fs.writeFileSync(at(f), s);

function restore() {
  for (const item of COPY) {
    fs.rmSync(at(item), { recursive: true, force: true });
    fs.cpSync(path.join(ROOT, item), at(item), { recursive: true });
  }
}

function runSuite(script) {
  try {
    execFileSync(process.execPath, [script], {
      cwd: ROOT, stdio: "pipe",
      env: { ...process.env, QD_HTML: at("index.html") }
    });
    return 0;
  } catch (e) {
    return e.status == null ? 1 : e.status;
  }
}

function swap(from, to) {
  const src = read("app.js");
  const n = src.split(from).length - 1;
  if (n !== 1) throw new Error(`anchor found ${n} times, expected 1: ${from.slice(0, 70)}`);
  write("app.js", src.replace(from, to));
}

const SUITE = "tests/test_app.js";

const MUTATIONS = [
  { id: "N1", name: "the value computed outside the table is thrown away",
    why: "this is the bug as it shipped: three Universes with a caption promising a line and no line",
    apply: () => swap("benchmarkValue: inTable != null ? inTable : (fallbackBenchmarkValue == null ? null : fallbackBenchmarkValue)",
                      "benchmarkValue: inTable != null ? inTable : null") },

  { id: "N2", name: "the outside value overrides the row that is in the table",
    why: "same fund drawn from two sources; the bar and the line could disagree on screen",
    apply: () => swap("benchmarkValue: inTable != null ? inTable : (fallbackBenchmarkValue == null ? null : fallbackBenchmarkValue)",
                      "benchmarkValue: fallbackBenchmarkValue != null ? fallbackBenchmarkValue : inTable") },

  { id: "N3", name: "the benchmark argument is ignored and the first fund of the Universe is used",
    why: "a plausible 'just take the loaded series' shortcut that draws a line for the wrong fund",
    apply: () => swap("      [benchInst], state.momentum.seriesByInstrument, state.momentum.volumeSeriesByInstrument,",
                      "      [state.momentum.universeInstruments[0] || benchInst], state.momentum.seriesByInstrument, state.momentum.volumeSeriesByInstrument,") },

  { id: "N4", name: "a benchmark with no prices reports 0 instead of nothing",
    why: "a flat line at zero reads as a real measurement; absence has to look like absence",
    apply: () => swap("    return row && row.trailingReturnPct != null ? row.trailingReturnPct : null;",
                      "    return row && row.trailingReturnPct != null ? row.trailingReturnPct : 0;") },

  { id: "N5", name: "the benchmark row is found by position instead of by ticker",
    why: "the line would track whatever sits on top of the current sort",
    apply: () => swap("    const bench = rows.find((r) => r.ticker === benchmarkTicker);",
                      "    const bench = rows[0];") },

  { id: "N6", name: "the wiring never asks for the outside value",
    why: "the pure shaper can be right while the one caller still hands it nothing -- which is what happened",
    apply: () => swap("      inTable ? null : benchmarkTrailingReturn(benchInst));", "      null);") },

  { id: "N7", name: "the benchmark is computed with a different lookback than the table",
    why: "two formulas for one number; the line would drift from the bars without ever looking broken",
    apply: () => swap("      momentumRankParams(), state.momentum.volBaselinePeriods\n    )[0];",
                      "      Object.assign({}, momentumRankParams(), { lookbackPeriods: momentumRankParams().lookbackPeriods + 1 }),\n      state.momentum.volBaselinePeriods\n    )[0];") }
];

restore();
if (runSuite(SUITE) !== 0) {
  console.error("the unmutated suite does not pass -- fix that before trusting any mutant");
  process.exit(1);
}
console.log("baseline: tests/test_app.js passes on the unmutated page\n");

let escaped = 0;
for (const m of MUTATIONS) {
  restore();
  try {
    m.apply();
  } catch (e) {
    console.error(`${m.id} could not be applied: ${e.message}`);
    escaped += 1;
    continue;
  }
  const code = runSuite(SUITE);
  if (code === 0) {
    console.error(`${m.id} ${m.name} ESCAPED  (${m.why})`);
    escaped += 1;
  } else {
    console.log(`${m.id} ${m.name} caught  (${m.why})`);
  }
}
restore();

if (escaped > 0) {
  console.error(`\n${escaped} mutation(s) went unnoticed -- the suite cannot be trusted as written`);
  process.exit(1);
}
console.log(`\nall ${MUTATIONS.length} mutations caught -- the suite can go red`);
