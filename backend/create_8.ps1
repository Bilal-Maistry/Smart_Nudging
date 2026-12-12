# create_8.ps1 - M8: React dashboard (frontend\) plus the backend timeline endpoint it reads.
# Put this file in C:\Games\sustainable-dining\backend and run:
#   powershell -ExecutionPolicy Bypass -File .\create_8.ps1
$ErrorActionPreference = "Stop"
$root = $PSScriptRoot
$utf8 = New-Object System.Text.UTF8Encoding $false

function W([string]$rel, [string]$content) {
    $full = Join-Path $root $rel
    New-Item -ItemType Directory -Force -Path (Split-Path $full) | Out-Null
    [System.IO.File]::WriteAllText($full, $content, $utf8)
    Write-Host "wrote $rel"
}

$main = "src\main\java\com\sustainabledining"
$test = "src\test\java\com\sustainabledining"

W "$main\workflow\DeploymentRepository.java" @'
package com.sustainabledining.workflow;

import java.util.List;
import java.util.Optional;
import java.util.UUID;
import org.springframework.data.domain.Pageable;
import org.springframework.data.jpa.repository.JpaRepository;
import org.springframework.data.jpa.repository.Query;
import org.springframework.data.repository.query.Param;

public interface DeploymentRepository extends JpaRepository<Deployment, UUID> {
    Optional<Deployment> findByMealIdAndSupersededFalse(UUID mealId);

    /** Active deployments of a whole semester, with their layouts (for the timeline). */
    @Query("select d from Deployment d join fetch d.candidate where d.meal.semester.id = :sid and d.superseded = false")
    List<Deployment> activeForSemester(@Param("sid") UUID semesterId);

    /** Most recent first: deployments of meals before `idx` (used for recent nudge exposure). */
    @Query("select d from Deployment d where d.meal.semester.id = :sid and d.superseded = false "
            + "and d.meal.mealIndex < :idx order by d.meal.mealIndex desc")
    List<Deployment> findEarlier(@Param("sid") UUID semesterId, @Param("idx") int mealIndex, Pageable page);
}
'@

W "$main\workflow\RecommendationRepository.java" @'
package com.sustainabledining.workflow;

import java.util.List;
import java.util.Optional;
import java.util.UUID;
import org.springframework.data.jpa.repository.JpaRepository;

public interface RecommendationRepository extends JpaRepository<Recommendation, UUID> {
    Optional<Recommendation> findByMealIdAndSupersededFalse(UUID mealId);
    List<Recommendation> findByMealSemesterIdAndSupersededFalse(UUID semesterId);
}
'@

W "$main\workflow\MealMetricsRepository.java" @'
package com.sustainabledining.workflow;

import com.sustainabledining.meal.MealType;
import java.util.List;
import java.util.Optional;
import java.util.UUID;
import org.springframework.data.domain.Pageable;
import org.springframework.data.jpa.repository.JpaRepository;
import org.springframework.data.jpa.repository.Query;
import org.springframework.data.repository.query.Param;

public interface MealMetricsRepository extends JpaRepository<MealMetrics, UUID> {
    Optional<MealMetrics> findByMealIdAndSupersededFalse(UUID mealId);
    List<MealMetrics> findByMealIdOrderByCreatedAtAsc(UUID mealId);
    List<MealMetrics> findByMealSemesterIdAndSupersededFalse(UUID semesterId);

    /** The learner log: evaluated meals before `idx` that train the learner, in deployment order. */
    @Query("select m from MealMetrics m where m.meal.semester.id = :sid and m.superseded = false "
            + "and m.learnerUpdate = true and m.meal.mealIndex < :idx order by m.meal.mealIndex asc")
    List<MealMetrics> learnerRows(@Param("sid") UUID semesterId, @Param("idx") int mealIndex);

    /** Most recent first: earlier evaluated meals of the same type that have a waste value (safety history). */
    @Query("select m from MealMetrics m where m.meal.semester.id = :sid and m.superseded = false "
            + "and m.logWaste is not null and m.meal.mealType = :type and m.meal.mealIndex < :idx "
            + "order by m.meal.mealIndex desc")
    List<MealMetrics> sameTypeHistory(@Param("sid") UUID semesterId, @Param("type") MealType type,
                                      @Param("idx") int mealIndex, Pageable page);
}
'@

W "$main\workflow\TimelineService.java" @'
package com.sustainabledining.workflow;

import com.sustainabledining.common.ApiException;
import com.sustainabledining.meal.*;
import com.sustainabledining.semester.SemesterRepository;
import java.time.LocalDate;
import java.util.*;
import org.springframework.stereotype.Service;
import org.springframework.transaction.annotation.Transactional;

/** One row per meal of a semester with what was deployed and how it scored. Feeds the dashboard charts. */
@Service
@Transactional(readOnly = true)
public class TimelineService {

    public record TimelineRow(UUID mealId, int mealIndex, LocalDate date, MealType mealType, Phase phase,
                              MealState state, EvalStatus evalStatus, boolean forceP0, String source,
                              List<String> labels, Double d, boolean override, Double reward,
                              Double carbonPerAttendee, Double wasteGPerAttendee, Double eligibleUptake,
                              int safetyEvents, boolean rollback) {}

    private final SemesterRepository semesters;
    private final MealPeriodRepository meals;
    private final RecommendationRepository recommendations;
    private final DeploymentRepository deployments;
    private final MealMetricsRepository metrics;
    private final SafetyEventRepository events;

    public TimelineService(SemesterRepository semesters, MealPeriodRepository meals,
                           RecommendationRepository recommendations, DeploymentRepository deployments,
                           MealMetricsRepository metrics, SafetyEventRepository events) {
        this.semesters = semesters;
        this.meals = meals;
        this.recommendations = recommendations;
        this.deployments = deployments;
        this.metrics = metrics;
        this.events = events;
    }

    public List<TimelineRow> timeline(UUID semesterId) {
        if (!semesters.existsById(semesterId)) {
            throw ApiException.notFound("semester", semesterId);
        }
        Map<UUID, Recommendation> recs = new HashMap<>();
        recommendations.findByMealSemesterIdAndSupersededFalse(semesterId).forEach(r -> recs.put(r.getMeal().getId(), r));
        Map<UUID, Deployment> deps = new HashMap<>();
        deployments.activeForSemester(semesterId).forEach(d -> deps.put(d.getMeal().getId(), d));
        Map<UUID, MealMetrics> mms = new HashMap<>();
        metrics.findByMealSemesterIdAndSupersededFalse(semesterId).forEach(m -> mms.put(m.getMeal().getId(), m));
        Map<UUID, List<SafetyEvent>> evs = new HashMap<>();
        events.findByMealSemesterIdAndSupersededFalseOrderByCreatedAtAsc(semesterId)
                .forEach(e -> evs.computeIfAbsent(e.getMeal().getId(), k -> new ArrayList<>()).add(e));

        List<TimelineRow> out = new ArrayList<>();
        for (MealPeriod m : meals.findBySemesterIdOrderByMealIndexAsc(semesterId)) {
            Recommendation r = recs.get(m.getId());
            Deployment d = deps.get(m.getId());
            MealMetrics mm = mms.get(m.getId());
            List<SafetyEvent> e = evs.getOrDefault(m.getId(), List.of());
            out.add(new TimelineRow(m.getId(), m.getMealIndex(), m.getMealDate(), m.getMealType(), m.getPhase(),
                    m.getState(), m.getEvalStatus(), m.isForceP0(), r == null ? null : r.getSource(),
                    d == null ? List.of() : d.getCandidate().getGeneratingLabels(),
                    d == null ? null : d.getCandidate().getD(),
                    d != null && d.getOverrideReason() != null,
                    mm == null ? null : mm.getReward(), mm == null ? null : mm.getCarbonPerAttendee(),
                    mm == null ? null : mm.getWasteGPerAttendee(), mm == null ? null : mm.getEligibleUptake(),
                    e.size(), e.stream().anyMatch(x -> "ROLLBACK".equals(x.getAction()))));
        }
        return out;
    }
}
'@

W "$main\workflow\TimelineController.java" @'
package com.sustainabledining.workflow;

import com.sustainabledining.workflow.TimelineService.TimelineRow;
import java.util.List;
import java.util.UUID;
import org.springframework.web.bind.annotation.*;

@RestController
public class TimelineController {
    private final TimelineService timeline;

    public TimelineController(TimelineService timeline) {
        this.timeline = timeline;
    }

    /** Every meal of the semester in order, with its deployed layout, metrics and safety events. */
    @GetMapping("/api/semesters/{id}/timeline")
    public List<TimelineRow> timeline(@PathVariable UUID id) {
        return timeline.timeline(id);
    }
}
'@

W "$test\workflow\TimelineTest.java" @'
package com.sustainabledining.workflow;

import static org.springframework.test.web.servlet.request.MockMvcRequestBuilders.get;
import static org.springframework.test.web.servlet.result.MockMvcResultMatchers.*;

import com.sustainabledining.catalog.Dish;
import com.sustainabledining.catalog.DishRepository;
import com.sustainabledining.meal.*;
import com.sustainabledining.meal.MealDtos.PlanItem;
import com.sustainabledining.meal.MealDtos.PlanRequest;
import com.sustainabledining.semester.SemesterDtos.CreateSemesterRequest;
import com.sustainabledining.semester.SemesterMode;
import com.sustainabledining.semester.SemesterService;
import com.sustainabledining.workflow.WorkflowDtos.*;
import java.math.BigDecimal;
import java.time.LocalDate;
import java.util.List;
import java.util.UUID;
import org.junit.jupiter.api.Test;
import org.springframework.beans.factory.annotation.Autowired;
import org.springframework.boot.test.autoconfigure.web.servlet.AutoConfigureMockMvc;
import org.springframework.boot.test.context.SpringBootTest;
import org.springframework.context.annotation.Import;
import org.springframework.test.context.ActiveProfiles;
import org.springframework.test.web.servlet.MockMvc;
import org.springframework.transaction.annotation.Transactional;

@SpringBootTest
@AutoConfigureMockMvc
@ActiveProfiles("test")
@Transactional
@Import(WorkflowTest.FakeConfig.class)
class TimelineTest {
    @Autowired MockMvc mvc;
    @Autowired FakeMlGateway fake;
    @Autowired DishRepository dishes;
    @Autowired SemesterService semesters;
    @Autowired MealPeriodRepository meals;
    @Autowired MealService mealService;
    @Autowired WorkflowService workflow;

    @Test
    void theTimelineListsEveryMealWithWhatWasDeployedAndHowItScored() throws Exception {
        fake.reset();
        Dish chicken = dishes.save(new Dish("Chicken Curry", "non_veg", new BigDecimal("1.60"), new BigDecimal("150"), true));
        Dish dal = dishes.save(new Dish("Dal Tadka", "pulse", new BigDecimal("0.35"), new BigDecimal("180"), true));
        Dish rice = dishes.save(new Dish("Rice", "staple", new BigDecimal("0.25"), new BigDecimal("200"), false));
        List<PlanItem> menu = List.of(new PlanItem(chicken.getId(), ItemRole.ELIGIBLE, 1),
                new PlanItem(dal.getId(), ItemRole.ELIGIBLE, 2), new PlanItem(rice.getId(), ItemRole.FIXED, 4));
        UUID semesterId = semesters.create(new CreateSemesterRequest("Timeline", SemesterMode.LIVE,
                LocalDate.of(2026, 7, 6), 1000, null, null, null, null, null)).id();

        fake.nextEvents = List.of(FakeMlGateway.event("ALERT_ONLY", List.of()));
        for (int t = 0; t < 2; t++) {
            UUID id = meals.findBySemesterIdAndMealIndex(semesterId, t).orElseThrow().getId();
            mealService.plan(id, new PlanRequest(820, menu));
            workflow.recommend(id);
            workflow.deploy(id, new DeployRequest(null, "tester", null));
            List<ObservedItem> items = mealService.get(id).items().stream()
                    .map(i -> new ObservedItem(i.id(), 200, null)).toList();
            workflow.observe(id, new ObservationRequest(800, new BigDecimal("24000"), items, "tester"), "MANUAL");
            workflow.evaluate(id);
        }

        mvc.perform(get("/api/semesters/" + semesterId + "/timeline"))
                .andExpect(status().isOk())
                .andExpect(jsonPath("$.length()").value(336))
                .andExpect(jsonPath("$[0].state").value("EVALUATED"))
                .andExpect(jsonPath("$[0].source").value("BASELINE"))
                .andExpect(jsonPath("$[0].labels[0]").value("P0"))
                .andExpect(jsonPath("$[0].wasteGPerAttendee").value(30.0))
                .andExpect(jsonPath("$[0].safetyEvents").value(1))
                .andExpect(jsonPath("$[0].rollback").value(false))
                .andExpect(jsonPath("$[1].safetyEvents").value(0))
                .andExpect(jsonPath("$[2].state").value("PLANNED"))
                .andExpect(jsonPath("$[2].labels.length()").value(0))
                .andExpect(jsonPath("$[2].reward").doesNotExist());
    }
}
'@

W "..\frontend\package.json" @'
{
  "name": "sustainable-dining-dashboard",
  "private": true,
  "version": "0.8.0",
  "type": "module",
  "scripts": {
    "dev": "vite",
    "build": "vite build",
    "preview": "vite preview"
  },
  "dependencies": {
    "react": "18.3.1",
    "react-dom": "18.3.1"
  },
  "devDependencies": {
    "@vitejs/plugin-react": "4.3.1",
    "vite": "5.4.8"
  }
}
'@

W "..\frontend\vite.config.js" @'
import { defineConfig } from "vite";
import react from "@vitejs/plugin-react";

// The dashboard talks to the Spring Boot backend through this proxy, so the backend needs no CORS setup.
export default defineConfig({
  plugins: [react()],
  server: {
    port: 5173,
    proxy: { "/api": { target: "http://localhost:8080", changeOrigin: true } },
  },
});
'@

W "..\frontend\index.html" @'
<!doctype html>
<html lang="en">
  <head>
    <meta charset="UTF-8" />
    <meta name="viewport" content="width=device-width, initial-scale=1.0" />
    <title>Mess counter</title>
    <link rel="preconnect" href="https://fonts.googleapis.com" />
    <link rel="preconnect" href="https://fonts.gstatic.com" crossorigin />
    <link href="https://fonts.googleapis.com/css2?family=Atkinson+Hyperlegible:wght@400;700&family=Bricolage+Grotesque:opsz,wght@12..96,600;12..96,800&display=swap" rel="stylesheet" />
  </head>
  <body>
    <div id="root"></div>
    <script type="module" src="/src/main.jsx"></script>
  </body>
</html>
'@

W "..\frontend\README.md" @'
# Mess counter dashboard (M8)

React + Vite. Talks to the Spring Boot backend on port 8080 through the Vite proxy (`/api`).

    npm install      # once
    npm run dev      # then open http://localhost:5173

Needs the backend running (and, for recommendations and scoring, the ML service on 8001;
for demo semesters, the simulator on 8002).

- Next meal: plan the menu, get the layout, serve it (or override with a reason), record what happened.
  Demo semesters are played by the simulator instead.
- Safety checks: open alerts, mark them as reviewed.
- The semester, meal by meal: nudge on the counter, carbon, plate waste and score, with one-week averages.
- Meal log: every served meal; corrections re-score that meal and all later ones.
- Import CSV (live semesters): menus and observations, with a check-only mode.
'@

W "..\frontend\src\main.jsx" @'
import { StrictMode } from "react";
import { createRoot } from "react-dom/client";
import App from "./App.jsx";
import "./styles.css";

createRoot(document.getElementById("root")).render(
  <StrictMode>
    <App />
  </StrictMode>,
);
'@

W "..\frontend\src\App.jsx" @'
import { useCallback, useEffect, useState } from "react";
import { api } from "./api.js";
import { errorText, formatDate } from "./format.js";
import NewSemester from "./components/NewSemester.jsx";
import NextMeal from "./components/NextMeal.jsx";
import Alerts from "./components/Alerts.jsx";
import Ledger from "./components/Ledger.jsx";
import Charts from "./components/Charts.jsx";
import MealLog from "./components/MealLog.jsx";
import ImportPanel from "./components/ImportPanel.jsx";

const STORE_KEY = "dining.semester";

function remembered() {
  try {
    return localStorage.getItem(STORE_KEY);
  } catch {
    return null;
  }
}

export default function App() {
  const [semesters, setSemesters] = useState(null);
  const [selectedId, setSelectedId] = useState(remembered());
  const [creating, setCreating] = useState(false);
  const [version, setVersion] = useState(0);
  const [timeline, setTimeline] = useState([]);
  const [tab, setTab] = useState("log");
  const [error, setError] = useState(null);

  const refresh = useCallback(() => setVersion((v) => v + 1), []);

  useEffect(() => {
    api.semesters()
      .then((list) => {
        setSemesters(list);
        setError(null);
        if (list.length && !list.some((s) => s.id === selectedId)) setSelectedId(list[0].id);
      })
      .catch(setError);
  }, [version]); // eslint-disable-line react-hooks/exhaustive-deps

  useEffect(() => {
    if (!selectedId) return;
    try {
      localStorage.setItem(STORE_KEY, selectedId);
    } catch {
      /* private window: just don't remember */
    }
    api.timeline(selectedId).then(setTimeline).catch(setError);
  }, [selectedId, version]);

  const semester = semesters?.find((s) => s.id === selectedId) || null;

  return (
    <div className="page">
      <header className="masthead">
        <div className="brand">
          <span className="brand-mark" aria-hidden="true" />
          <div>
            <h1>Mess counter</h1>
            <p className="brand-sub">Self-correcting serving order for lower-carbon, lower-waste meals</p>
          </div>
        </div>
        <div className="semester-pick">
          <label htmlFor="semester">Semester</label>
          <select id="semester" value={selectedId || ""} onChange={(e) => setSelectedId(e.target.value)}
                  disabled={!semesters?.length}>
            {!semesters?.length && <option value="">No semesters yet</option>}
            {semesters?.map((s) => (
              <option key={s.id} value={s.id}>
                {s.name} ({s.mode === "LIVE" ? "live" : `demo, ${s.simScenario.toLowerCase().replaceAll("_", " ")}`})
              </option>
            ))}
          </select>
          <button className="btn quiet" onClick={() => setCreating((c) => !c)}>
            {creating ? "Close" : "New semester"}
          </button>
        </div>
      </header>

      {error && <pre className="banner error">{errorText(error)}</pre>}

      {creating && (
        <NewSemester
          onCreated={(s) => {
            setCreating(false);
            setSelectedId(s.id);
            refresh();
          }}
        />
      )}

      {semesters && !semesters.length && !creating && (
        <section className="empty">
          <h2>Start with a semester</h2>
          <p>
            A live semester is run by the mess team meal by meal. A demo semester plays the meals against the
            simulator, which is the quickest way to see the whole loop.
          </p>
          <button className="btn primary" onClick={() => setCreating(true)}>New semester</button>
        </section>
      )}

      {semester && (
        <>
          <p className="semester-line">
            {semester.name}: {semester.mealCount} meals from {formatDate(semester.startDate)},{" "}
            {semester.enrolledStudents} students enrolled.{" "}
            {semester.referenceFitted ? "Baseline reference fitted." : "Baseline still being collected."}
          </p>
          <div className="grid">
            <NextMeal semester={semester} version={version} onChange={refresh} timeline={timeline} />
            <aside className="side">
              <Alerts semester={semester} version={version} onChange={refresh} />
              <Ledger timeline={timeline} />
            </aside>
          </div>
          <Charts timeline={timeline} />
          <section className="lower">
            <div className="tabs" role="tablist">
              <button role="tab" aria-selected={tab === "log"} className={tab === "log" ? "tab on" : "tab"}
                      onClick={() => setTab("log")}>Meal log</button>
              {semester.mode === "LIVE" && (
                <button role="tab" aria-selected={tab === "import"} className={tab === "import" ? "tab on" : "tab"}
                        onClick={() => setTab("import")}>Import CSV</button>
              )}
            </div>
            {tab === "log" || semester.mode !== "LIVE"
              ? <MealLog semester={semester} timeline={timeline} onChange={refresh} />
              : <ImportPanel semester={semester} onChange={refresh} />}
          </section>
        </>
      )}
    </div>
  );
}
'@

W "..\frontend\src\api.js" @'
// Thin client for the Spring Boot API. Every call resolves to parsed JSON or throws ApiError.

export class ApiError extends Error {
  constructor(status, body) {
    super(body?.message || `request failed (HTTP ${status})`);
    this.status = status;
    this.code = body?.error || "HTTP_" + status;
    this.details = body?.details || [];
  }
}

async function request(method, path, body, isForm = false) {
  const init = { method, headers: {} };
  if (body !== undefined) {
    if (isForm) {
      init.body = body;
    } else {
      init.headers["Content-Type"] = "application/json";
      init.body = JSON.stringify(body);
    }
  }
  let res;
  try {
    res = await fetch(path, init);
  } catch {
    throw new ApiError(0, { error: "BACKEND_UNREACHABLE", message: "The backend is not reachable. Is it running on port 8080?" });
  }
  const text = await res.text();
  let data = null;
  try {
    data = text ? JSON.parse(text) : null;
  } catch {
    data = { message: text };
  }
  if (!res.ok) throw new ApiError(res.status, data);
  return data;
}

const get = (p) => request("GET", p);
const post = (p, b) => request("POST", p, b);
const put = (p, b) => request("PUT", p, b);

export const api = {
  semesters: () => get("/api/semesters"),
  semester: (id) => get(`/api/semesters/${id}`),
  createSemester: (body) => post("/api/semesters", body),
  nextMeal: (id) => get(`/api/semesters/${id}/meals/next`),
  meal: (id) => get(`/api/meals/${id}`),
  timeline: (id) => get(`/api/semesters/${id}/timeline`),
  dishes: () => get("/api/dishes"),
  plan: (mealId, body) => put(`/api/meals/${mealId}/plan`, body),
  recommend: (mealId) => post(`/api/meals/${mealId}/recommend`),
  recommendation: (mealId) => get(`/api/meals/${mealId}/recommendation`),
  deploy: (mealId, body) => post(`/api/meals/${mealId}/deploy`, body),
  observe: (mealId, body) => post(`/api/meals/${mealId}/observation`, body),
  evaluate: (mealId) => post(`/api/meals/${mealId}/evaluate`),
  correct: (mealId, body) => post(`/api/meals/${mealId}/observation/correction`, body),
  observations: (mealId) => get(`/api/meals/${mealId}/observations`),
  safetyEvents: (id) => get(`/api/semesters/${id}/safety-events?unacknowledged=true`),
  acknowledge: (eventId, by) => post(`/api/safety-events/${eventId}/acknowledge`, { by }),
  runDemo: (id, meals) => post(`/api/semesters/${id}/demo/run?meals=${meals}`),
  importCsv: (id, kind, file, dryRun, enteredBy) => {
    const form = new FormData();
    form.append("file", file);
    const q = new URLSearchParams({ dryRun: String(dryRun) });
    if (kind === "observations" && enteredBy) q.set("enteredBy", enteredBy);
    return request("POST", `/api/semesters/${id}/import/${kind}?${q}`, form, true);
  },
};
'@

W "..\frontend\src\format.js" @'
// Small display helpers shared by the components.

export const MEAL_NAMES = { BREAKFAST: "Breakfast", LUNCH: "Lunch", DINNER: "Dinner" };
export const PHASE_NAMES = { BASELINE: "Baseline", WARMUP: "Warm-up", ADAPTIVE: "Adaptive" };

// What each policy does to the counter, in the manager's words.
export const POLICY_NAMES = {
  P0: "standard order",
  P1: "light nudge",
  P2: "medium nudge",
  P3: "strong nudge",
};

export function formatDate(iso) {
  if (!iso) return "";
  const d = new Date(iso + "T00:00:00");
  return d.toLocaleDateString("en-IN", { weekday: "short", day: "numeric", month: "short" });
}

export function num(v, digits = 2) {
  return v === null || v === undefined || Number.isNaN(v) ? "–" : Number(v).toFixed(digits);
}

export function signed(v, digits = 3) {
  if (v === null || v === undefined) return "–";
  return (v >= 0 ? "+" : "−") + Math.abs(v).toFixed(digits);
}

export function pct(v, digits = 1) {
  if (v === null || v === undefined || !Number.isFinite(v)) return "–";
  return (v >= 0 ? "+" : "−") + Math.abs(v * 100).toFixed(digits) + "%";
}

export function mean(values) {
  const xs = values.filter((v) => v !== null && v !== undefined && Number.isFinite(v));
  return xs.length ? xs.reduce((a, b) => a + b, 0) / xs.length : null;
}

export function strongestPolicy(labels) {
  if (!labels || labels.length === 0) return null;
  return [...labels].sort().at(-1);
}

export function policyText(labels) {
  if (!labels || labels.length === 0) return "–";
  const names = labels.map((l) => POLICY_NAMES[l] || l);
  return labels.length > 1 ? `${labels.join(" = ")} (same order)` : `${labels[0]}, ${names[0]}`;
}

// Carbon score 0 (lowest in the catalogue) .. 1 (highest) -> leaf green .. masala brown.
export function carbonColor(score) {
  // Square root spreads the many low-carbon dishes apart from the few very high ones (mutton is the 1.0).
  const s = Math.sqrt(Math.max(0, Math.min(1, score ?? 0.25)));
  const a = [47, 125, 79];
  const b = [138, 90, 58];
  const c = a.map((x, i) => Math.round(x + (b[i] - x) * s));
  return `rgb(${c[0]}, ${c[1]}, ${c[2]})`;
}

export function errorText(e) {
  if (!e) return "";
  const extra = (e.details || []).slice(0, 6).map((d) => `${d.field}: ${d.message}`);
  return [e.message, ...extra].join("\n");
}
'@

W "..\frontend\src\styles.css" @'
/* Mess counter: stainless steel, leaf green for low carbon, turmeric for checks, chilli for rollbacks. */
:root {
  --bg: #e6eae7;
  --panel: #f7f9f7;
  --ink: #17241e;
  --muted: #56665e;
  --line: #c6d0ca;
  --steel-1: #dfe4e1;
  --steel-2: #b9c2bd;
  --leaf: #2f7d4f;
  --turmeric: #c98f0a;
  --turmeric-soft: #f6ecd2;
  --chili: #b5412e;
  --chili-soft: #f6dcd6;
  --p0: #a2ada7;
  --p1: #9cc7a6;
  --p2: #4f9b6a;
  --p3: #22603c;
  --band-baseline: rgba(23, 36, 30, 0.06);
  --band-warmup: rgba(201, 143, 10, 0.08);
  --radius-s: 6px;
  --radius-l: 14px;
  --display: "Bricolage Grotesque", "Segoe UI", system-ui, sans-serif;
  --text: "Atkinson Hyperlegible", "Segoe UI", system-ui, sans-serif;
  color-scheme: light;
}

@media (prefers-color-scheme: dark) {
  :root:not([data-theme="light"]) {
    --bg: #111613;
    --panel: #19201c;
    --ink: #e3ebe6;
    --muted: #9badA4;
    --line: #2d3832;
    --steel-1: #27302b;
    --steel-2: #3a4540;
    --turmeric-soft: #3a2f12;
    --chili-soft: #3d1f19;
    --p0: #66726b;
    --p1: #6d9a78;
    --p2: #4f9b6a;
    --p3: #8fd1a5;
    --band-baseline: rgba(227, 235, 230, 0.05);
    --band-warmup: rgba(201, 143, 10, 0.1);
    color-scheme: dark;
  }
}

* { box-sizing: border-box; }
body {
  margin: 0;
  background: var(--bg);
  color: var(--ink);
  font: 16px/1.5 var(--text);
  font-variant-numeric: tabular-nums;
}
h1, h2, h3 { font-family: var(--display); font-weight: 600; line-height: 1.15; margin: 0; }
h2 { font-size: 1.3rem; }
h3 { font-size: 1.05rem; }
p { margin: 0; }
button, input, select { font: inherit; color: inherit; }
:focus-visible { outline: 3px solid var(--turmeric); outline-offset: 2px; }
.sr-only { position: absolute; width: 1px; height: 1px; overflow: hidden; clip: rect(0 0 0 0); }

.page { max-width: 1240px; margin: 0 auto; padding: 20px 16px 64px; }

/* ---------------------------------------------------------------- masthead */
.masthead { display: flex; flex-wrap: wrap; gap: 16px 32px; align-items: center; justify-content: space-between; padding-bottom: 18px; }
.brand { display: flex; gap: 14px; align-items: center; }
.brand h1 { font-size: 1.9rem; font-weight: 800; letter-spacing: -0.02em; }
.brand-sub { color: var(--muted); font-size: 0.92rem; }
.brand-mark {
  width: 44px; height: 44px; border-radius: 10px; flex: none;
  background:
    linear-gradient(90deg, var(--leaf) 0 33%, transparent 33% 36%, var(--p2) 36% 64%, transparent 64% 67%, #8a5a3a 67%) 50% 70% / 80% 46% no-repeat,
    linear-gradient(180deg, var(--steel-1), var(--steel-2));
}
.semester-pick { display: flex; gap: 10px; align-items: center; flex-wrap: wrap; }
.semester-pick label { color: var(--muted); font-size: 0.9rem; }
.semester-pick select { min-width: 260px; max-width: 100%; }
.semester-line { color: var(--muted); margin: 4px 0 16px; }

/* ---------------------------------------------------------------- controls */
select, input {
  border: 1px solid var(--line); background: var(--panel); border-radius: var(--radius-s);
  padding: 8px 10px; min-height: 40px; width: 100%;
}
input[type="radio"] { width: auto; min-height: 0; }
input[type="file"] { padding: 6px; }
label { display: grid; gap: 4px; font-size: 0.92rem; color: var(--muted); }
label > input, label > select { color: var(--ink); }
.btn {
  border: 1px solid var(--line); background: var(--panel); border-radius: 999px;
  padding: 9px 18px; min-height: 40px; cursor: pointer; white-space: nowrap;
}
.btn:hover { border-color: var(--muted); }
.btn:disabled { opacity: 0.5; cursor: default; }
.btn.primary { background: var(--leaf); border-color: var(--leaf); color: #fff; font-weight: 700; }
.btn.primary:hover { filter: brightness(1.08); }
.btn.quiet { background: transparent; }
.btn.small { padding: 4px 12px; min-height: 30px; font-size: 0.88rem; }

.banner { padding: 10px 14px; border-radius: var(--radius-s); margin: 12px 0; white-space: pre-wrap; font: inherit; }
.banner.error { background: var(--chili-soft); border-left: 4px solid var(--chili); }
.banner.warn { background: var(--turmeric-soft); border-left: 4px solid var(--turmeric); }
.hint { color: var(--muted); font-size: 0.93rem; max-width: 72ch; }
.reason { font-size: 1.02rem; max-width: 72ch; }
.tag { font-size: 0.8rem; padding: 2px 8px; border-radius: 999px; }
.tag.warn { background: var(--turmeric-soft); }

/* ---------------------------------------------------------------- layout */
.grid { display: grid; grid-template-columns: minmax(0, 1fr) 340px; gap: 20px; align-items: start; }
@media (max-width: 960px) { .grid { grid-template-columns: 1fr; } }
.panel { background: var(--panel); border-radius: var(--radius-l); padding: 22px; }
.side { display: grid; gap: 28px; }
.empty { padding: 48px 0; display: grid; gap: 14px; justify-items: start; max-width: 60ch; }
.new-semester { display: grid; gap: 16px; margin-bottom: 20px; }
.fields { display: grid; grid-template-columns: repeat(auto-fit, minmax(200px, 1fr)); gap: 12px; }
.segmented { display: inline-flex; border: 1px solid var(--line); border-radius: 999px; padding: 3px; gap: 3px; flex-wrap: wrap; }
.seg { border: 0; background: transparent; border-radius: 999px; padding: 6px 14px; cursor: pointer; }
.seg.on { background: var(--ink); color: var(--panel); }

/* ---------------------------------------------------------------- next meal */
.next-meal { display: grid; gap: 16px; }
.meal-title { display: flex; flex-wrap: wrap; gap: 8px 14px; align-items: baseline; }
.meal-title h2 { font-size: 1.75rem; font-weight: 800; letter-spacing: -0.015em; }
.meal-no { color: var(--muted); }
.phase { font-size: 0.85rem; padding: 2px 10px; border-radius: 999px; border: 1px solid var(--line); }
.phase-baseline { background: var(--band-baseline); }
.phase-warmup { background: var(--turmeric-soft); }
.phase-adaptive { background: color-mix(in srgb, var(--leaf) 16%, transparent); }

.steps { list-style: none; padding: 0; margin: 0; display: flex; flex-wrap: wrap; gap: 6px; }
.steps li { display: flex; align-items: center; gap: 8px; padding: 5px 12px 5px 5px; border-radius: 999px; color: var(--muted); font-size: 0.9rem; }
.steps .step-no { width: 24px; height: 24px; border-radius: 50%; display: grid; place-items: center; border: 1px solid var(--line); font-size: 0.8rem; }
.steps li.done { color: var(--ink); }
.steps li.done .step-no { background: var(--leaf); border-color: var(--leaf); color: #fff; }
.steps li.now { background: var(--ink); color: var(--panel); }
.steps li.now .step-no { border-color: var(--panel); }
.step-body { display: grid; gap: 14px; }
.plan-grid, .obs-grid { display: grid; grid-template-columns: repeat(auto-fit, minmax(190px, 1fr)); gap: 12px; }
.portions { border: 1px solid var(--line); border-radius: var(--radius-s); padding: 12px; margin: 0;
  display: grid; grid-template-columns: repeat(auto-fit, minmax(170px, 1fr)); gap: 10px; }
.portions legend { padding: 0 6px; color: var(--muted); font-size: 0.92rem; }
.serve-row { display: flex; flex-wrap: wrap; gap: 12px; align-items: end; }
.serve-row label { min-width: 200px; }
.serve-row .grow { flex: 1 1 280px; }
.serve-row progress { width: 220px; height: 10px; accent-color: var(--leaf); }

/* ---------------------------------------------------------------- the counter */
.counter {
  display: grid; grid-auto-flow: column; grid-auto-columns: minmax(0, 1fr); gap: 10px;
  padding: 14px 14px 10px; border-radius: 10px;
  background: linear-gradient(180deg, var(--steel-1) 0%, var(--steel-2) 100%);
  box-shadow: inset 0 1px 0 rgba(255, 255, 255, 0.5), inset 0 -3px 0 rgba(0, 0, 0, 0.12);
}
.tray-cell { display: grid; gap: 6px; min-width: 0; }
.tray-cell.fixed { opacity: 0.82; }
.tray-cell.fixed:first-of-type, .tray-cell:not(.fixed) + .tray-cell.fixed { border-left: 2px dashed rgba(0, 0, 0, 0.18); padding-left: 10px; }
.tray-well { height: 132px; display: flex; align-items: flex-end; border-radius: 6px;
  background: rgba(0, 0, 0, 0.12); box-shadow: inset 0 2px 6px rgba(0, 0, 0, 0.25); padding: 5px; }
.counter.compact .tray-well { height: 78px; }
.tray { width: 100%; height: var(--fill); border-radius: 4px; display: flex; align-items: flex-end; padding: 6px; color: #fff;
  box-shadow: inset 0 1px 0 rgba(255, 255, 255, 0.25); transition: height 0.35s ease, width 0.35s ease; }
.tray.empty { background: transparent; border: 1px dashed rgba(0, 0, 0, 0.3); }
.tray-name { font-weight: 700; font-size: 0.86rem; line-height: 1.15; text-shadow: 0 1px 2px rgba(0, 0, 0, 0.35); overflow-wrap: anywhere; }
.counter.compact .tray-name { font-size: 0.74rem; }
.tray-meta { display: grid; font-size: 0.78rem; color: var(--ink); line-height: 1.3; }
.carbon-key { display: flex; flex-wrap: wrap; align-items: center; gap: 8px; font-size: 0.82rem; color: var(--muted); }
.carbon-ramp { width: 90px; height: 8px; border-radius: 4px; background: linear-gradient(90deg, rgb(47, 125, 79), rgb(138, 90, 58)); }
.key-gap { margin-left: 12px; }
@media (prefers-reduced-motion: reduce) { .tray { transition: none; } }
/* Phones: the counter turns into a top-to-bottom list, tray length showing how noticeable the slot is. */
@media (max-width: 640px) {
  .counter { grid-auto-flow: row; grid-auto-columns: auto; gap: 8px; padding: 10px; }
  .tray-cell { grid-template-columns: minmax(0, 1fr) 92px; align-items: center; gap: 8px; }
  .tray-cell.fixed:first-of-type, .tray-cell:not(.fixed) + .tray-cell.fixed { border-left: 0; padding-left: 0; border-top: 2px dashed rgba(0, 0, 0, 0.18); padding-top: 8px; }
  .tray-well, .counter.compact .tray-well { height: 46px; align-items: stretch; }
  .tray { height: auto; width: var(--fill); align-items: center; }
  .tray-meta { font-size: 0.74rem; }
  .counter.compact .tray-cell { grid-template-columns: 1fr; }
  .counter.compact .tray-well { height: 36px; }
}

.candidates { display: grid; gap: 12px; }
.candidate { display: grid; gap: 10px; padding: 14px; border: 1px solid var(--line); border-radius: 12px; cursor: pointer; color: var(--ink); position: relative; }
.candidate input { position: absolute; top: 18px; right: 16px; }
.candidate.picked { border-color: var(--leaf); box-shadow: 0 0 0 2px color-mix(in srgb, var(--leaf) 35%, transparent); }
.candidate.blocked { opacity: 0.55; cursor: not-allowed; }
.candidate-head { display: flex; flex-wrap: wrap; gap: 6px 12px; align-items: baseline; padding-right: 28px; }
.candidate-stats { display: flex; flex-wrap: wrap; gap: 6px 22px; margin: 0; font-size: 0.88rem; }
.candidate-stats dt { color: var(--muted); }
.candidate-stats dd { margin: 0; font-weight: 700; }
.served { display: grid; gap: 10px; padding-top: 6px; }

.result { display: flex; gap: 12px; align-items: center; justify-content: space-between; padding: 10px 14px;
  border-radius: var(--radius-s); background: color-mix(in srgb, var(--leaf) 12%, transparent); border-left: 4px solid var(--leaf); }
.result.warnish { background: var(--turmeric-soft); border-left-color: var(--turmeric); }
.result ul { margin: 6px 0 0; padding-left: 18px; }
.import-box .result, .log .result { display: block; }

/* ---------------------------------------------------------------- side */
.alerts { display: grid; gap: 10px; }
.alerts h2 { display: flex; justify-content: space-between; align-items: baseline; gap: 8px; }
.alerts .count { font-family: var(--text); font-size: 0.88rem; font-weight: 400; color: var(--muted); }
.alerts ul { list-style: none; padding: 0; margin: 0; display: grid; gap: 10px; }
.alert { background: var(--turmeric-soft); border-left: 4px solid var(--turmeric); border-radius: var(--radius-s); padding: 10px 12px; display: grid; gap: 6px; justify-items: start; }
.alert.rollback { background: var(--chili-soft); border-left-color: var(--chili); }
.alert-what { font-weight: 700; }
.alert-detail { font-size: 0.88rem; }

.ledger dl { margin: 10px 0 0; display: grid; gap: 14px; }
.ledger dl > div { border-top: 1px solid var(--line); padding-top: 10px; }
.ledger dt { color: var(--muted); font-size: 0.88rem; }
.ledger dd { margin: 0; font-family: var(--display); font-size: 1.8rem; font-weight: 600; }
.ledger dd small { font-family: var(--text); font-size: 0.9rem; color: var(--muted); font-weight: 400; }
.ledger dl p { font-size: 0.86rem; color: var(--muted); }

/* ---------------------------------------------------------------- charts */
.charts { margin-top: 36px; }
.charts-head { display: grid; gap: 4px; margin-bottom: 8px; }
.readout { color: var(--muted); min-height: 1.5em; font-size: 0.93rem; }
.readout strong { color: var(--ink); }
.track { margin: 0; }
.track figcaption { font-size: 0.86rem; color: var(--muted); margin: 10px 0 2px 64px; }
.track svg, .week-axis { display: block; width: 100%; height: auto; overflow: visible; }
.band-baseline { fill: var(--band-baseline); }
.band-warmup { fill: var(--band-warmup); }
.hover-line { stroke: var(--ink); stroke-width: 1; opacity: 0.5; }
.axis-text text, text.axis-text { fill: var(--muted); font-size: 12px; font-family: var(--text); }
.week-axis text { fill: var(--muted); font-size: 11px; font-family: var(--text); }
.point { fill: var(--muted); opacity: 0.45; }
.avg-line { fill: none; stroke: var(--leaf); stroke-width: 2.2; }
.reference-line { stroke: var(--ink); stroke-dasharray: 4 4; stroke-width: 1; opacity: 0.55; }
.rollback-dot { fill: var(--chili); }
.legend { display: flex; flex-wrap: wrap; gap: 6px 18px; font-size: 0.84rem; color: var(--muted); margin: 6px 0 0 64px; }
.legend i { display: inline-block; width: 12px; height: 12px; border-radius: 3px; margin-right: 6px; vertical-align: -1px; }
.legend i.dot { border-radius: 50%; background: var(--chili); width: 9px; height: 9px; }

/* ---------------------------------------------------------------- lower */
.lower { margin-top: 36px; }
.tabs { display: flex; gap: 4px; border-bottom: 1px solid var(--line); margin-bottom: 16px; }
.tab { border: 0; background: transparent; padding: 10px 14px; cursor: pointer; color: var(--muted); border-bottom: 3px solid transparent; margin-bottom: -1px; }
.tab.on { color: var(--ink); border-bottom-color: var(--leaf); font-weight: 700; }
.table-wrap { overflow-x: auto; }
table { width: 100%; border-collapse: collapse; font-size: 0.92rem; }
th { text-align: left; color: var(--muted); font-weight: 400; padding: 6px 10px; border-bottom: 1px solid var(--line); white-space: nowrap; }
td { padding: 7px 10px; border-bottom: 1px solid var(--line); white-space: nowrap; }
.r { text-align: right; }
.row-rollback td:first-child { box-shadow: inset 4px 0 0 var(--chili); }
.row-form td { white-space: normal; background: var(--panel); padding: 16px; }
.correction { display: grid; gap: 12px; }
.log { display: grid; grid-template-columns: minmax(0, 1fr); gap: 12px; justify-items: start; }
.log .table-wrap { width: 100%; max-width: 100%; }
th { position: relative; }
.log-empty { padding: 12px 0; }
.imports { display: grid; grid-template-columns: repeat(auto-fit, minmax(300px, 1fr)); gap: 20px; }
.import-box { display: grid; gap: 10px; align-content: start; background: var(--panel); border-radius: var(--radius-l); padding: 18px; }
.example { font-size: 0.85rem; background: var(--bg); padding: 6px 8px; border-radius: 4px; overflow-x: auto; white-space: nowrap; }
.import-list { font-size: 0.9rem; }
'@

W "..\frontend\src\components\Alerts.jsx" @'
import { useEffect, useState } from "react";
import { api } from "../api.js";
import { errorText, num } from "../format.js";
import { rememberedName } from "./Candidates.jsx";

const RULES = {
  WASTE_SPIKE: "Plate waste jumped well above the baseline",
  WASTE_SUSTAINED: "Plate waste stayed high over the last three meals of this type",
  UPTAKE_DROP: "Students took far fewer counter dishes than usual",
  UPTAKE_SUSTAINED: "Students kept taking fewer counter dishes",
};

/** Safety checks that fired and nobody has looked at yet. */
export default function Alerts({ semester, version, onChange }) {
  const [events, setEvents] = useState([]);
  const [error, setError] = useState(null);

  useEffect(() => {
    api.safetyEvents(semester.id).then(setEvents).catch(setError);
  }, [semester.id, version]);

  async function ack(id) {
    try {
      await api.acknowledge(id, rememberedName() || "manager");
      onChange();
    } catch (e) {
      setError(e);
    }
  }

  const shown = [...events].reverse().slice(0, 6);
  return (
    <section className="alerts" aria-labelledby="alerts-title">
      <h2 id="alerts-title">
        Safety checks <span className="count">{events.length ? `${events.length} open` : "all clear"}</span>
      </h2>
      {!events.length && <p className="hint">Nothing to review. When waste or uptake moves outside the baseline range, it shows up here.</p>}
      <ul>
        {shown.map((e) => (
          <li key={e.id} className={e.action === "ROLLBACK" ? "alert rollback" : "alert"}>
            <p className="alert-what">{RULES[e.rule] || e.rule}</p>
            <p className="alert-detail">
              Meal {e.mealIndex + 1}.{" "}
              {e.action === "ROLLBACK"
                ? `The next meal of this type goes back to the standard order, and ${e.cooldownLabels.join(", ")} ${e.cooldownLabels.length > 1 ? "are" : "is"} paused for three meals.`
                : "The standard order was on the counter, so nothing is paused."}
              {" "}Measured {num(e.observedValue, 3)} against a limit of {num(e.threshold, 3)}.
            </p>
            <button className="btn quiet small" onClick={() => ack(e.id)}>Mark as reviewed</button>
          </li>
        ))}
      </ul>
      {events.length > shown.length && <p className="hint">{events.length - shown.length} older checks not shown.</p>}
      {error && <pre className="banner error">{errorText(error)}</pre>}
    </section>
  );
}
'@

W "..\frontend\src\components\Candidates.jsx" @'
import { useState } from "react";
import { api } from "../api.js";
import { errorText, num, policyText } from "../format.js";
import Counter, { CarbonKey } from "./Counter.jsx";

const REASONS = {
  BASELINE_NEUTRAL: "Baseline week: the standard order is always served, so there is something to compare against.",
  WARMUP_ROUND_ROBIN: "Warm-up: every layout is tried in turn so the learner sees each one.",
  HIGHEST_UCB: "Chosen by the learner: best expected result, plus a bonus for layouts it is still unsure about.",
  FORCED_P0_ROLLBACK: "Back to the standard order: the last meal of this type tripped a safety check.",
  SINGLE_LAYOUT_ONLY: "Every policy gives the same order for this menu, so there is nothing to choose.",
  ALL_ALTERNATIVES_COOLING_DOWN: "Every nudged layout is paused after a safety check, so the standard order is served.",
};

export function reasonText(code) {
  return REASONS[code] || code;
}

export function rememberedName() {
  try {
    return localStorage.getItem("dining.name") || "";
  } catch {
    return "";
  }
}

export function rememberName(name) {
  try {
    localStorage.setItem("dining.name", name);
  } catch {
    /* ignore */
  }
}

/** The recommended layout and its alternatives; serve the recommendation or override it with a reason. */
export default function Candidates({ meal, semester, rec, onDeployed }) {
  const [picked, setPicked] = useState(rec.recommendedCandidateId);
  const [reason, setReason] = useState("");
  const [who, setWho] = useState(rememberedName());
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState(null);

  const ordered = [...rec.candidates].sort((a, b) => (b.recommended ? 1 : 0) - (a.recommended ? 1 : 0) || a.d - b.d);
  const override = picked !== rec.recommendedCandidateId;

  async function serve(e) {
    e.preventDefault();
    setBusy(true);
    setError(null);
    try {
      rememberName(who.trim());
      await api.deploy(meal.id, {
        deployedBy: who.trim(),
        candidateId: override ? picked : null,
        overrideReason: override ? reason.trim() : null,
      });
      onDeployed();
    } catch (err) {
      setError(err);
    } finally {
      setBusy(false);
    }
  }

  return (
    <form className="step-body" onSubmit={serve}>
      <p className="reason">{reasonText(rec.reasonCode)}</p>
      <CarbonKey />
      <div className="candidates">
        {ordered.map((c) => (
          <label key={c.id} className={[
            "candidate",
            c.id === picked ? "picked" : "",
            c.excludedByCooldown ? "blocked" : "",
          ].join(" ")}>
            <input type="radio" name="candidate" value={c.id} checked={c.id === picked}
                   disabled={c.excludedByCooldown} onChange={() => setPicked(c.id)} />
            <div className="candidate-head">
              <strong>{c.recommended ? "Recommended" : "Alternative"}</strong>
              <span>{policyText(c.labels)}</span>
              {c.excludedByCooldown && <span className="tag warn">Paused after a safety check</span>}
            </div>
            <Counter dishOrder={c.dishOrder} items={meal.items} slots={semester.slots} compact={!c.recommended} />
            <dl className="candidate-stats">
              <div><dt>Nudge strength</dt><dd>{num(c.d, 3)}</dd></div>
              {c.predMean !== null && c.predMean !== undefined && (
                <div><dt>Expected score</dt><dd>{num(c.predMean, 3)}</dd></div>
              )}
              {c.bonus !== null && c.bonus !== undefined && (
                <div><dt>Uncertainty bonus</dt><dd>{num(c.bonus, 3)}</dd></div>
              )}
            </dl>
          </label>
        ))}
      </div>
      <div className="serve-row">
        <label>Served by<input value={who} required maxLength={100} onChange={(e) => setWho(e.target.value)} placeholder="Your name" /></label>
        {override && (
          <label className="grow">Why not the recommendation?
            <input value={reason} required onChange={(e) => setReason(e.target.value)} placeholder="For example: paneer ran short" />
          </label>
        )}
        <button className="btn primary" disabled={busy}>
          {busy ? "Saving…" : override ? "Serve this layout instead" : "Serve the recommendation"}
        </button>
      </div>
      {error && <pre className="banner error">{errorText(error)}</pre>}
    </form>
  );
}
'@

W "..\frontend\src\components\Charts.jsx" @'
import { useMemo, useState } from "react";
import { MEAL_NAMES, formatDate, mean, num, policyText, signed } from "../format.js";

const W = 1000;          // drawing units; the SVG scales to the panel width
const LEFT = 64;
const RIGHT = 12;
const PER_WEEK = 21;

const POLICY_COLORS = { P0: "var(--p0)", P1: "var(--p1)", P2: "var(--p2)", P3: "var(--p3)" };

function rolling(values, window) {
  const out = [];
  for (let i = 0; i < values.length; i++) {
    const slice = values.slice(Math.max(0, i - window + 1), i + 1).filter((v) => v !== null && v !== undefined);
    out.push(slice.length >= Math.min(window, 3) ? slice.reduce((a, b) => a + b, 0) / slice.length : null);
  }
  return out;
}

function extent(values, pad = 0.08) {
  const xs = values.filter((v) => v !== null && v !== undefined && Number.isFinite(v));
  if (!xs.length) return [0, 1];
  let lo = Math.min(...xs);
  let hi = Math.max(...xs);
  if (lo === hi) { lo -= 1; hi += 1; }
  const p = (hi - lo) * pad;
  return [lo - p, hi + p];
}

/** The semester at a glance: one shared meal axis, four tracks. Hover any track to read one meal. */
export default function Charts({ timeline }) {
  const [hover, setHover] = useState(null);
  const n = timeline.length;
  const x = (i) => LEFT + (i + 0.5) * ((W - LEFT - RIGHT) / Math.max(n, 1));
  const step = (W - LEFT - RIGHT) / Math.max(n, 1);
  const baselineEnd = timeline.findIndex((r) => r.phase !== "BASELINE");
  const warmupEnd = timeline.findIndex((r) => r.phase === "ADAPTIVE");
  const scored = timeline.some((r) => r.state === "EVALUATED");

  const series = useMemo(() => {
    const carbon = timeline.map((r) => r.carbonPerAttendee);
    const waste = timeline.map((r) => r.wasteGPerAttendee);
    const reward = timeline.map((r) => r.reward);
    const base = timeline.filter((r) => r.phase === "BASELINE");
    return {
      carbon, waste, reward,
      carbonAvg: rolling(carbon, PER_WEEK), wasteAvg: rolling(waste, PER_WEEK), rewardAvg: rolling(reward, PER_WEEK),
      carbonBase: mean(base.map((r) => r.carbonPerAttendee)),
      wasteBase: mean(base.map((r) => r.wasteGPerAttendee)),
    };
  }, [timeline]);

  if (!n) return null;

  function onMove(e) {
    const svg = e.currentTarget;
    const box = svg.getBoundingClientRect();
    const ux = ((e.clientX - box.left) / box.width) * W;
    const i = Math.floor((ux - LEFT) / step);
    setHover(i >= 0 && i < n ? i : null);
  }

  const h = hover !== null ? timeline[hover] : null;
  const bands = (height) => (
    <g aria-hidden="true">
      {baselineEnd > 0 && <rect x={LEFT} y={0} width={baselineEnd * step} height={height} className="band-baseline" />}
      {warmupEnd > baselineEnd && baselineEnd >= 0 &&
        <rect x={LEFT + baselineEnd * step} y={0} width={(warmupEnd - baselineEnd) * step} height={height} className="band-warmup" />}
      {hover !== null && <line x1={x(hover)} x2={x(hover)} y1={0} y2={height} className="hover-line" />}
    </g>
  );

  return (
    <section className="charts" aria-labelledby="charts-title">
      <div className="charts-head">
        <h2 id="charts-title">The semester, meal by meal</h2>
        <p className="readout" aria-live="polite">
          {h ? (
            <>
              <strong>{MEAL_NAMES[h.mealType]}, {formatDate(h.date)}</strong>{" "}
              {h.state === "EVALUATED"
                ? <>served {policyText(h.labels)}; carbon {num(h.carbonPerAttendee, 3)} kg, waste {num(h.wasteGPerAttendee, 1)} g
                    {h.reward !== null && <>, score {signed(h.reward)}</>}
                    {h.rollback && <>, rolled back</>}</>
                : <>not served yet</>}
            </>
          ) : scored ? "Point at a meal to read it. Lines are one-week averages; the shaded weeks are the baseline and the warm-up." : "No meals scored yet."}
        </p>
      </div>
      <Track title="Nudge on the counter" height={70} onMove={onMove} onLeave={() => setHover(null)} bands={bands}
             axis={["strong", "none"]}>
        {timeline.map((r, i) => r.d !== null && r.d !== undefined && (
          <rect key={r.mealId} x={x(i) - step * 0.4} width={Math.max(step * 0.8, 0.8)}
                y={70 - 6 - Math.min(1, r.d / 0.6) * 58} height={Math.max(1, Math.min(1, r.d / 0.6) * 58)}
                fill={POLICY_COLORS[[...r.labels].sort().at(-1)] || "var(--p0)"} />
        ))}
        {timeline.map((r, i) => r.rollback && (
          <circle key={"rb" + r.mealId} cx={x(i)} cy={8} r={3.2} className="rollback-dot" />
        ))}
      </Track>
      <Line title="Carbon per student (kg)" values={series.carbon} avg={series.carbonAvg} reference={series.carbonBase}
            x={x} n={n} onMove={onMove} onLeave={() => setHover(null)} bands={bands} digits={2} />
      <Line title="Plate waste per student (g)" values={series.waste} avg={series.wasteAvg} reference={series.wasteBase}
            x={x} n={n} onMove={onMove} onLeave={() => setHover(null)} bands={bands} digits={0} />
      <Line title="Score (above 0 beats the baseline)" values={series.reward} avg={series.rewardAvg} reference={0}
            x={x} n={n} onMove={onMove} onLeave={() => setHover(null)} bands={bands} digits={2} />
      <svg viewBox={`0 0 ${W} 22`} className="week-axis" aria-hidden="true">
        {Array.from({ length: Math.ceil(n / PER_WEEK) }, (_, k) => (
          <text key={k} x={LEFT + (k + 0.5) * PER_WEEK * step} y={15} textAnchor="middle">Week {k + 1}</text>
        ))}
      </svg>
      <div className="legend">
        <span><i style={{ background: "var(--p0)" }} />P0 standard order</span>
        <span><i style={{ background: "var(--p1)" }} />P1 light nudge</span>
        <span><i style={{ background: "var(--p2)" }} />P2 medium nudge</span>
        <span><i style={{ background: "var(--p3)" }} />P3 strong nudge</span>
        <span><i className="dot" />rollback</span>
      </div>
    </section>
  );
}

function Track({ title, height, children, onMove, onLeave, bands, axis }) {
  return (
    <figure className="track">
      <figcaption>{title}</figcaption>
      <svg viewBox={`0 0 ${W} ${height}`} onMouseMove={onMove} onMouseLeave={onLeave} role="img" aria-label={title}>
        {bands(height)}
        {axis && (
          <g className="axis-text">
            <text x={LEFT - 8} y={14} textAnchor="end">{axis[0]}</text>
            <text x={LEFT - 8} y={height - 6} textAnchor="end">{axis[1]}</text>
          </g>
        )}
        {children}
      </svg>
    </figure>
  );
}

function Line({ title, values, avg, reference, x, n, onMove, onLeave, bands, digits }) {
  const height = 110;
  const top = 8;
  const bottom = height - 8;
  const [lo, hi] = extent([...values, reference]);
  const y = (v) => bottom - ((v - lo) / (hi - lo)) * (bottom - top);
  let path = "";
  let pen = false;
  avg.forEach((v, i) => {
    if (v === null || v === undefined) { pen = false; return; }
    path += `${pen ? "L" : "M"}${x(i).toFixed(1)},${y(v).toFixed(1)}`;
    pen = true;
  });
  const has = values.some((v) => v !== null && v !== undefined);
  return (
    <figure className="track">
      <figcaption>{title}</figcaption>
      <svg viewBox={`0 0 ${W} ${height}`} onMouseMove={onMove} onMouseLeave={onLeave} role="img" aria-label={title}>
        {bands(height)}
        <g className="axis-text">
          <text x={LEFT - 8} y={top + 8} textAnchor="end">{num(hi, digits)}</text>
          <text x={LEFT - 8} y={bottom} textAnchor="end">{num(lo, digits)}</text>
        </g>
        {reference !== null && reference !== undefined && has && (
          <line x1={LEFT} x2={W - RIGHT} y1={y(reference)} y2={y(reference)} className="reference-line" />
        )}
        {values.map((v, i) => v !== null && v !== undefined && (
          <circle key={i} cx={x(i)} cy={y(v)} r={1.7} className="point" />
        ))}
        <path d={path} className="avg-line" />
        {!has && <text x={W / 2} y={height / 2} textAnchor="middle" className="axis-text">No data yet</text>}
      </svg>
    </figure>
  );
}
'@

W "..\frontend\src\components\Counter.jsx" @'
import { carbonColor, num } from "../format.js";

/**
 * The serving counter seen from the queue: slots left to right in the order students reach them, each tray
 * drawn as large as that slot is visible, coloured by the dish's carbon footprint. This is what a layout
 * actually changes, so it is the main picture of the dashboard.
 */
export default function Counter({ dishOrder, items, slots, compact = false }) {
  const byName = new Map((items || []).map((i) => [i.dishName, i]));
  const eligibleSlots = slots.filter((s) => s.eligibleSlot).sort((a, b) => a.slotIndex - b.slotIndex);
  const fixedSlots = slots.filter((s) => !s.eligibleSlot).sort((a, b) => a.slotIndex - b.slotIndex);
  const fixedItems = (items || []).filter((i) => i.role === "FIXED");

  const trays = [
    ...eligibleSlots.map((s, k) => ({ slot: s, item: byName.get(dishOrder?.[k]) || null, name: dishOrder?.[k] })),
    ...fixedSlots.map((s) => {
      const item = fixedItems.find((i) => i.standardSlot === s.slotIndex) || null;
      return { slot: s, item, name: item?.dishName };
    }),
  ];

  return (
    <div className={compact ? "counter compact" : "counter"} role="list" aria-label="Serving counter, first slot on the left">
      {trays.map(({ slot, item, name }) => {
        const vis = Number(slot.visibility);
        const filled = Boolean(name);
        return (
          <div key={slot.slotIndex} role="listitem" className={slot.eligibleSlot ? "tray-cell" : "tray-cell fixed"}>
            <div className="tray-well">
              <div
                className={filled ? "tray" : "tray empty"}
                style={{
                  "--fill": `${30 + 70 * vis}%`,
                  background: filled ? carbonColor(item ? Number(item.carbonScore) : 0.5) : undefined,
                }}
                title={item ? `${item.dishName}: ${num(item.carbonFactorSnapshot, 2)} kg CO2e per serving` : "empty slot"}
              >
                {filled && <span className="tray-name">{prettyDish(name)}</span>}
              </div>
            </div>
            {!compact && (
              <div className="tray-meta">
                <span>{slot.eligibleSlot ? `Slot ${slot.slotIndex}` : "Fixed"}</span>
                <span>{Math.round(vis * 100)}% notice</span>
                {item && <span>{num(item.carbonFactorSnapshot, 2)} kg</span>}
              </div>
            )}
          </div>
        );
      })}
    </div>
  );
}

export function prettyDish(name) {
  if (!name) return "";
  return name.replaceAll("_", " ").replace(/^./, (c) => c.toUpperCase());
}

export function CarbonKey() {
  return (
    <div className="carbon-key" aria-hidden="true">
      <span>Lower carbon</span>
      <span className="carbon-ramp" />
      <span>Higher carbon</span>
      <span className="key-gap">Taller tray = noticed by more students</span>
    </div>
  );
}
'@

W "..\frontend\src\components\ImportPanel.jsx" @'
import { useState } from "react";
import { api } from "../api.js";
import { MEAL_NAMES, errorText, formatDate, signed } from "../format.js";

const KINDS = {
  menus: {
    title: "Menus",
    columns: "date, meal_type, dish, slot, expected_attendance, and optionally role",
    example: "2026-07-06,LUNCH,Dal Tadka,1,820,",
  },
  observations: {
    title: "What was served",
    columns: "date, meal_type, dish, portions_taken, attendance, total_waste_g, and optionally waste_g",
    example: "2026-07-06,LUNCH,Dal Tadka,212,,804,23150",
  },
};

/** Bulk entry from spreadsheets. Check a file first; nothing is saved unless the whole file is valid. */
export default function ImportPanel({ semester, onChange }) {
  return (
    <div className="imports">
      <ImportBox semester={semester} kind="menus" onChange={onChange} />
      <ImportBox semester={semester} kind="observations" onChange={onChange} />
    </div>
  );
}

function ImportBox({ semester, kind, onChange }) {
  const meta = KINDS[kind];
  const [file, setFile] = useState(null);
  const [busy, setBusy] = useState(false);
  const [result, setResult] = useState(null);
  const [error, setError] = useState(null);

  async function send(dryRun) {
    setBusy(true);
    setError(null);
    setResult(null);
    try {
      const res = await api.importCsv(semester.id, kind, file, dryRun, "csv-import");
      setResult(res);
      if (!dryRun) onChange();
    } catch (e) {
      setError(e);
    } finally {
      setBusy(false);
    }
  }

  return (
    <div className="import-box">
      <h3>{meta.title}</h3>
      <p className="hint">One row per dish per meal. Columns: {meta.columns}.</p>
      <code className="example">{meta.example}</code>
      {kind === "observations" && (
        <p className="hint">Baseline meals are served in the standard order automatically. Later meals need their layout chosen on this page first.</p>
      )}
      <input type="file" accept=".csv,text/csv" onChange={(e) => setFile(e.target.files?.[0] || null)}
             aria-label={`${meta.title} CSV file`} />
      <div className="serve-row">
        <button className="btn" disabled={!file || busy} onClick={() => send(true)}>Check the file</button>
        <button className="btn primary" disabled={!file || busy} onClick={() => send(false)}>
          {busy ? "Importing…" : "Import"}
        </button>
      </div>
      {result && (
        <div className="result" role="status">
          <p>{result.dryRun ? "The file is valid. Nothing was saved." : "Imported."} {result.rowsRead} rows, {result.mealsAffected} meals.</p>
          <ul className="import-list">
            {result.meals.slice(0, 8).map((m) => (
              <li key={m.mealIndex}>
                {MEAL_NAMES[m.mealType]}, {formatDate(m.date)}{m.reward !== null && m.reward !== undefined ? `: score ${signed(m.reward)}` : ""}
                {m.safetyEvents ? `, ${m.safetyEvents} safety check${m.safetyEvents > 1 ? "s" : ""}` : ""}
              </li>
            ))}
            {result.meals.length > 8 && <li>and {result.meals.length - 8} more</li>}
          </ul>
        </div>
      )}
      {error && <pre className="banner error">{errorText(error)}</pre>}
    </div>
  );
}
'@

W "..\frontend\src\components\Ledger.jsx" @'
import { mean, num, pct } from "../format.js";

/** How the semester compares with its own baseline weeks so far. */
export default function Ledger({ timeline }) {
  const scored = timeline.filter((r) => r.state === "EVALUATED" && r.evalStatus !== "EXCLUDED_ZERO_ATTENDANCE");
  const base = scored.filter((r) => r.phase === "BASELINE");
  const after = scored.filter((r) => r.phase !== "BASELINE");
  const c0 = mean(base.map((r) => r.carbonPerAttendee));
  const c1 = mean(after.map((r) => r.carbonPerAttendee));
  const w0 = mean(base.map((r) => r.wasteGPerAttendee));
  const w1 = mean(after.map((r) => r.wasteGPerAttendee));
  const rollbacks = after.filter((r) => r.rollback).length;
  const overrides = timeline.filter((r) => r.override).length;
  const evaluated = timeline.filter((r) => r.state === "EVALUATED").length;

  return (
    <section className="ledger" aria-labelledby="ledger-title">
      <h2 id="ledger-title">So far</h2>
      <dl>
        <div>
          <dt>Meals scored</dt>
          <dd>{evaluated}<small> of {timeline.length}</small></dd>
        </div>
        <div>
          <dt>Carbon per student</dt>
          <dd>{num(c1 ?? c0, 3)}<small> kg</small></dd>
          <p>{after.length && c0 ? `${pct(c1 / c0 - 1)} against the baseline weeks` : "Baseline weeks only"}</p>
        </div>
        <div>
          <dt>Plate waste per student</dt>
          <dd>{num(w1 ?? w0, 1)}<small> g</small></dd>
          <p>{after.length && w0 ? `${pct(w1 / w0 - 1)} against the baseline weeks` : "Baseline weeks only"}</p>
        </div>
        <div>
          <dt>Rollbacks</dt>
          <dd>{rollbacks}</dd>
          <p>{overrides} manual override{overrides === 1 ? "" : "s"}</p>
        </div>
      </dl>
    </section>
  );
}
'@

W "..\frontend\src\components\MealLog.jsx" @'
import { useEffect, useState } from "react";
import { api } from "../api.js";
import { MEAL_NAMES, PHASE_NAMES, errorText, formatDate, num, signed } from "../format.js";
import ObservationForm from "./ObservationForm.jsx";

/** Served meals, newest first. A wrong entry can be corrected; later meals are then re-scored. */
export default function MealLog({ semester, timeline, onChange }) {
  const [limit, setLimit] = useState(30);
  const [open, setOpen] = useState(null);
  const [note, setNote] = useState(null);
  const served = timeline.filter((r) => r.state === "EVALUATED").reverse();

  if (!served.length) {
    return <p className="hint log-empty">Served meals appear here once they are scored.</p>;
  }
  return (
    <div className="log">
      {note && <p className="result" role="status">{note}</p>}
      <div className="table-wrap">
        <table>
          <thead>
            <tr>
              <th scope="col">Meal</th>
              <th scope="col">Date</th>
              <th scope="col">Week</th>
              <th scope="col">Served</th>
              <th scope="col" className="r">Score</th>
              <th scope="col" className="r">Carbon kg</th>
              <th scope="col" className="r">Waste g</th>
              <th scope="col">Checks</th>
              <th scope="col"><span className="sr-only">Actions</span></th>
            </tr>
          </thead>
          <tbody>
            {served.slice(0, limit).map((r) => (
              <Row key={r.mealId} r={r} semester={semester} open={open === r.mealId}
                   onToggle={() => setOpen(open === r.mealId ? null : r.mealId)}
                   onCorrected={(res) => {
                     setOpen(null);
                     setNote(`Meal ${res.mealIndex + 1} corrected (entry ${res.revision}). ${res.replayedMeals} meal${res.replayedMeals === 1 ? "" : "s"} re-scored, ${res.changes.length} changed.`);
                     onChange();
                   }} />
            ))}
          </tbody>
        </table>
      </div>
      {served.length > limit && <button className="btn quiet" onClick={() => setLimit(limit + 60)}>Show older meals</button>}
    </div>
  );
}

function Row({ r, semester, open, onToggle, onCorrected }) {
  return (
    <>
      <tr className={r.rollback ? "row-rollback" : undefined}>
        <td>{r.mealIndex + 1}. {MEAL_NAMES[r.mealType]}</td>
        <td>{formatDate(r.date)}</td>
        <td>{PHASE_NAMES[r.phase]}</td>
        <td>{r.labels.join(" = ")}{r.override ? " (override)" : ""}{r.source === "ROLLBACK" ? " (rollback)" : ""}</td>
        <td className="r">{r.reward === null ? "–" : signed(r.reward)}</td>
        <td className="r">{num(r.carbonPerAttendee, 3)}</td>
        <td className="r">{num(r.wasteGPerAttendee, 1)}</td>
        <td>{r.safetyEvents ? `${r.safetyEvents}${r.rollback ? ", rolled back" : ""}` : ""}</td>
        <td><button className="btn quiet small" aria-expanded={open} onClick={onToggle}>{open ? "Cancel" : "Correct"}</button></td>
      </tr>
      {open && (
        <tr className="row-form">
          <td colSpan={9}><Correction row={r} semester={semester} onCorrected={onCorrected} /></td>
        </tr>
      )}
    </>
  );
}

function Correction({ row, semester, onCorrected }) {
  const [state, setState] = useState(null);
  const [error, setError] = useState(null);

  useEffect(() => {
    let live = true;
    Promise.all([api.meal(row.mealId), api.observations(row.mealId)])
      .then(([meal, history]) => live && setState({ meal, current: history.find((h) => h.current) }))
      .catch((e) => live && setError(e));
    return () => {
      live = false;
    };
  }, [row.mealId]);
  if (error) return <pre className="banner error">{errorText(error)}</pre>;
  if (!state) return <p className="hint">Loading the entry…</p>;
  return (
    <div className="correction">
      <p className="hint">
        First entry: {state.current?.actualAttendance} students, {num(Number(state.current?.aggregateWasteG) / 1000, 2)} kg waste,
        entered by {state.current?.enteredBy}. Enter the right numbers for every dish. This meal and every later
        meal are re-scored; the layouts already served stay as they were.
        {semester.referenceFitted && row.phase === "BASELINE" && " Baseline meals cannot be corrected once the reference is fitted."}
      </p>
      <ObservationForm meal={state.meal} withReason submitLabel="Save correction" initial={state.current}
                       onSubmit={async (body) => onCorrected(await api.correct(row.mealId, body))} />
    </div>
  );
}
'@

W "..\frontend\src\components\NewSemester.jsx" @'
import { useState } from "react";
import { api } from "../api.js";
import { errorText } from "../format.js";

const SCENARIOS = [
  ["SUCCESSFUL_NUDGING", "Nudges work, little extra waste"],
  ["FAILED_SUBSTITUTION", "Nudged dishes get taken but wasted"],
  ["NUDGE_FATIGUE", "Nudges wear off with repetition"],
  ["CHANGING_PREFERENCES", "Tastes and attendance drift"],
  ["CONTEXT_DEPENDENT", "Nudges fail at dinner only"],
  ["AVOIDANCE_STRESS", "Strong nudges push students away"],
  ["NO_PLACEMENT_EFFECT", "Order makes no difference"],
];

export default function NewSemester({ onCreated }) {
  const [mode, setMode] = useState("SIMULATED_DEMO");
  const [name, setName] = useState("");
  const [startDate, setStartDate] = useState("2026-07-06");
  const [enrolled, setEnrolled] = useState(1000);
  const [seed, setSeed] = useState(100);
  const [scenario, setScenario] = useState("SUCCESSFUL_NUDGING");
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState(null);

  const demo = mode === "SIMULATED_DEMO";

  async function submit(e) {
    e.preventDefault();
    setBusy(true);
    setError(null);
    try {
      const body = {
        name: name.trim() || (demo ? `Demo ${scenario.toLowerCase().replaceAll("_", " ")} ${seed}` : "Live semester"),
        mode,
        startDate: demo ? "2026-07-06" : startDate,
        enrolledStudents: demo ? 1000 : Number(enrolled),
      };
      if (demo) Object.assign(body, { simSeed: Number(seed), simScenario: scenario });
      onCreated(await api.createSemester(body));
    } catch (err) {
      setError(err);
    } finally {
      setBusy(false);
    }
  }

  return (
    <form className="panel new-semester" onSubmit={submit}>
      <h2>New semester</h2>
      <div className="segmented" role="radiogroup" aria-label="Kind of semester">
        <button type="button" role="radio" aria-checked={demo} className={demo ? "seg on" : "seg"}
                onClick={() => setMode("SIMULATED_DEMO")}>Demo with the simulator</button>
        <button type="button" role="radio" aria-checked={!demo} className={!demo ? "seg on" : "seg"}
                onClick={() => setMode("LIVE")}>Live, run by the mess team</button>
      </div>
      <div className="fields">
        <label>Name<input value={name} onChange={(e) => setName(e.target.value)} placeholder="Optional" /></label>
        {demo ? (
          <>
            <label>Scenario
              <select value={scenario} onChange={(e) => setScenario(e.target.value)}>
                {SCENARIOS.map(([k, text]) => <option key={k} value={k}>{text}</option>)}
              </select>
            </label>
            <label>Seed<input type="number" min="0" value={seed} onChange={(e) => setSeed(e.target.value)} /></label>
          </>
        ) : (
          <>
            <label>First day<input type="date" value={startDate} onChange={(e) => setStartDate(e.target.value)} /></label>
            <label>Students enrolled
              <input type="number" min="1" value={enrolled} onChange={(e) => setEnrolled(e.target.value)} />
            </label>
          </>
        )}
      </div>
      {demo && <p className="hint">Demo semesters follow the simulator's calendar: 16 weeks from 6 July 2026, 1000 students.</p>}
      {error && <pre className="banner error">{errorText(error)}</pre>}
      <button className="btn primary" disabled={busy}>{busy ? "Creating…" : "Create semester"}</button>
    </form>
  );
}
'@

W "..\frontend\src\components\NextMeal.jsx" @'
import { useEffect, useRef, useState } from "react";
import { api } from "../api.js";
import { MEAL_NAMES, PHASE_NAMES, errorText, formatDate, num, policyText, signed } from "../format.js";
import Counter, { CarbonKey } from "./Counter.jsx";
import PlanMenu from "./PlanMenu.jsx";
import Candidates, { reasonText } from "./Candidates.jsx";
import ObservationForm from "./ObservationForm.jsx";

const STEPS = ["Plan the menu", "Get the layout", "Serve", "Record what happened", "Scored"];

function stepOf(meal) {
  if (!meal) return 4;
  if (meal.state === "PLANNED") return meal.items.length ? 1 : 0;
  return { RECOMMENDED: 2, DEPLOYED: 3, OBSERVED: 3, EVALUATED: 4 }[meal.state];
}

/** The meal the team should work on now, and the one action that moves it forward. */
export default function NextMeal({ semester, version, onChange, timeline }) {
  const [meal, setMeal] = useState(null);
  const [complete, setComplete] = useState(false);
  const [rec, setRec] = useState(null);
  const [result, setResult] = useState(null);
  const [editing, setEditing] = useState(false);
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState(null);

  useEffect(() => {
    let live = true;
    setError(null);
    api.nextMeal(semester.id)
      .then((m) => {
        if (!live) return;
        setComplete(false);
        setMeal(m);
        if (m.state === "RECOMMENDED" || m.state === "DEPLOYED") {
          api.recommendation(m.id).then((r) => live && setRec(r)).catch(setError);
        } else {
          setRec(null);
        }
      })
      .catch((e) => {
        if (!live) return;
        if (e.code === "SEMESTER_COMPLETE") {
          setComplete(true);
          setMeal(null);
        } else setError(e);
      });
    return () => {
      live = false;
    };
  }, [semester.id, version]);

  async function act(fn) {
    setBusy(true);
    setError(null);
    try {
      await fn();
      onChange();
    } catch (e) {
      setError(e);
    } finally {
      setBusy(false);
    }
  }

  const demo = semester.mode === "SIMULATED_DEMO";
  const step = stepOf(meal);

  return (
    <section className="panel next-meal" aria-labelledby="next-meal-title">
      {complete ? (
        <>
          <h2 id="next-meal-title">Semester complete</h2>
          <p>Every meal has been served and scored. The charts below show how the semester went.</p>
        </>
      ) : !meal ? (
        <p className="hint">{error ? "" : "Loading the next meal…"}</p>
      ) : (
        <>
          <div className="meal-title">
            <h2 id="next-meal-title">{MEAL_NAMES[meal.mealType]}, {formatDate(meal.date)}</h2>
            <span className={`phase phase-${meal.phase.toLowerCase()}`}>{PHASE_NAMES[meal.phase]} week</span>
            <span className="meal-no">Meal {meal.mealIndex + 1} of {semester.mealCount}</span>
          </div>
          {meal.forceP0 && (
            <p className="banner warn">The last {MEAL_NAMES[meal.mealType].toLowerCase()} tripped a safety check, so this one goes back to the standard order.</p>
          )}

          {demo ? (
            <DemoRunner semester={semester} onChange={onChange} timeline={timeline} />
          ) : (
            <>
              <ol className="steps" aria-label="Progress for this meal">
                {STEPS.map((s, i) => (
                  <li key={s} className={i < step ? "done" : i === step ? "now" : ""} aria-current={i === step ? "step" : undefined}>
                    <span className="step-no">{i + 1}</span>{s}
                  </li>
                ))}
              </ol>

              {step === 0 && <PlanMenu meal={meal} semester={semester} onSaved={onChange} />}

              {step === 1 && !editing && (
                <div className="step-body">
                  <p className="hint">Menu saved for {meal.expectedAttendance} students. Ask for today's layout when the dishes are ready to go out.</p>
                  <Counter dishOrder={meal.items.filter((i) => i.role === "ELIGIBLE")
                                       .sort((a, b) => a.standardSlot - b.standardSlot).map((i) => i.dishName)}
                           items={meal.items} slots={semester.slots} />
                  <CarbonKey />
                  <div className="serve-row">
                    <button className="btn primary" disabled={busy} onClick={() => act(() => api.recommend(meal.id))}>
                      {busy ? "Working out the layout…" : "Get today's layout"}
                    </button>
                    <button className="btn quiet" onClick={() => setEditing(true)}>Change the menu</button>
                  </div>
                </div>
              )}
              {step === 1 && editing && (
                <PlanMenu meal={meal} semester={semester} onSaved={() => { setEditing(false); onChange(); }} />
              )}

              {step === 2 && rec && <Candidates meal={meal} semester={semester} rec={rec} onDeployed={onChange} />}

              {step === 3 && meal.state === "DEPLOYED" && (
                <>
                  <Served meal={meal} semester={semester} rec={rec} timeline={timeline} />
                  <ObservationForm meal={meal} submitLabel="Save and score this meal"
                                   onSubmit={async (body) => {
                                     setResult(await api.observe(meal.id, body));
                                     onChange();
                                   }} />
                </>
              )}
              {step === 3 && meal.state === "OBSERVED" && (
                <div className="step-body">
                  <p className="banner warn">The numbers are saved but the meal could not be scored, usually because the ML service was not running.</p>
                  <button className="btn primary" disabled={busy}
                          onClick={() => act(async () => setResult(await api.evaluate(meal.id)))}>Score it now</button>
                </div>
              )}
            </>
          )}
        </>
      )}
      {result && !demo && <ResultNote result={result} onClose={() => setResult(null)} />}
      {error && <pre className="banner error">{errorText(error)}</pre>}
    </section>
  );
}

function Served({ meal, semester, rec, timeline }) {
  const row = timeline.find((r) => r.mealId === meal.id);
  const deployed = rec?.candidates.find((c) => row && sameLabels(c.labels, row.labels)) ||
    rec?.candidates.find((c) => c.recommended);
  if (!deployed) return null;
  return (
    <div className="served">
      <p className="hint">On the counter now: {policyText(deployed.labels)}. Fill this in after service.</p>
      <Counter dishOrder={deployed.dishOrder} items={meal.items} slots={semester.slots} compact />
    </div>
  );
}

function sameLabels(a, b) {
  return [...a].sort().join() === [...b].sort().join();
}

function ResultNote({ result, onClose }) {
  const events = result.safetyEvents || [];
  return (
    <div className={events.length ? "result warnish" : "result"} role="status">
      <p>
        Meal {result.mealIndex + 1} scored{result.reward !== null ? ` ${signed(result.reward)}` : " (baseline, not scored yet)"}.
        {" "}Carbon {num(result.carbonPerAttendee, 3)} kg and waste {num(result.wasteGPerAttendee, 1)} g per student.
        {events.length > 0 && ` ${events.length} safety check${events.length > 1 ? "s" : ""} tripped; see the alerts.`}
        {result.referenceFitted && result.evalStatus === "REFERENCE_INCOMPLETE" && " Baseline reference is now fitted."}
      </p>
      <button className="btn quiet small" onClick={onClose}>Dismiss</button>
    </div>
  );
}

/** Demo semesters: the simulator plays the mess, so the only control is how many meals to run. */
function DemoRunner({ semester, onChange, timeline }) {
  const [running, setRunning] = useState(0);
  const [done, setDone] = useState(0);
  const [error, setError] = useState(null);
  const stop = useRef(false);

  async function run(n) {
    stop.current = false;
    setRunning(n);
    setDone(0);
    setError(null);
    try {
      for (let i = 0; i < n && !stop.current; i++) {
        await api.runDemo(semester.id, 1);
        setDone(i + 1);
        if (i % 3 === 2 || i === n - 1) onChange();
      }
    } catch (e) {
      if (e.code !== "SEMESTER_COMPLETE") setError(e);
    } finally {
      setRunning(0);
      onChange();
    }
  }

  const lastRow = [...timeline].reverse().find((r) => r.state === "EVALUATED");
  return (
    <div className="step-body">
      <p className="hint">The simulator plans each menu, serves the chosen layout to 1000 simulated students and reports what they took and wasted.</p>
      <div className="serve-row">
        {running ? (
          <>
            <progress max={running} value={done} aria-label="Meals run" />
            <span>{done} of {running} meals</span>
            <button className="btn quiet" onClick={() => { stop.current = true; }}>Stop after this meal</button>
          </>
        ) : (
          <>
            <button className="btn primary" onClick={() => run(1)}>Run the next meal</button>
            <button className="btn" onClick={() => run(3)}>Run a day</button>
            <button className="btn" onClick={() => run(21)}>Run a week</button>
          </>
        )}
      </div>
      {lastRow && <LastServed semester={semester} row={lastRow} />}
      {error && <pre className="banner error">{errorText(error)}</pre>}
    </div>
  );
}

function LastServed({ semester, row }) {
  const [view, setView] = useState(null);
  useEffect(() => {
    let live = true;
    Promise.all([api.meal(row.mealId), api.recommendation(row.mealId)])
      .then(([meal, rec]) => live && setView({ meal, rec }))
      .catch(() => live && setView(null));
    return () => {
      live = false;
    };
  }, [row.mealId]);
  if (!view) return null;
  const served = view.rec.candidates.find((c) => sameLabels(c.labels, row.labels)) || view.rec.candidates.find((c) => c.recommended);
  return (
    <div className="served">
      <h3>Last served: {MEAL_NAMES[row.mealType].toLowerCase()} on {formatDate(row.date)}</h3>
      <p className="reason">{reasonText(view.rec.reasonCode)}</p>
      <Counter dishOrder={served.dishOrder} items={view.meal.items} slots={semester.slots} />
      <CarbonKey />
      <p className="hint">
        {policyText(row.labels)}. Score {row.reward === null ? "not scored (baseline)" : signed(row.reward)},
        carbon {num(row.carbonPerAttendee, 3)} kg and waste {num(row.wasteGPerAttendee, 1)} g per student
        {row.safetyEvents ? `, ${row.safetyEvents} safety check${row.safetyEvents > 1 ? "s" : ""} tripped` : ""}.
      </p>
    </div>
  );
}
'@

W "..\frontend\src\components\ObservationForm.jsx" @'
import { useState } from "react";
import { errorText } from "../format.js";
import { prettyDish } from "./Counter.jsx";
import { rememberName, rememberedName } from "./Candidates.jsx";

/**
 * After service: head count, total plate waste and portions taken of every dish. Also used for corrections,
 * where a reason is required. Waste is entered in kilograms (what the mess scale shows) and sent in grams.
 */
export default function ObservationForm({ meal, onSubmit, submitLabel, withReason = false, initial }) {
  const items = [...(meal.items || [])].sort((a, b) => a.standardSlot - b.standardSlot);
  const [attendance, setAttendance] = useState(initial?.actualAttendance ?? "");
  const [wasteKg, setWasteKg] = useState(initial ? String(Number(initial.aggregateWasteG) / 1000) : "");
  const [portions, setPortions] = useState(() => Object.fromEntries(items.map((i) => [i.id, ""])));
  const [who, setWho] = useState(rememberedName());
  const [reason, setReason] = useState("");
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState(null);

  async function submit(e) {
    e.preventDefault();
    setBusy(true);
    setError(null);
    try {
      rememberName(who.trim());
      const body = {
        actualAttendance: Number(attendance),
        aggregateWasteG: Math.round(Number(wasteKg) * 1000 * 100) / 100,
        items: items.map((i) => ({ menuItemId: i.id, portionsTaken: Number(portions[i.id] || 0), wasteG: null })),
        enteredBy: who.trim(),
      };
      if (withReason) body.reason = reason.trim();
      await onSubmit(body);
    } catch (err) {
      setError(err);
    } finally {
      setBusy(false);
    }
  }

  return (
    <form className="step-body" onSubmit={submit}>
      <div className="obs-grid">
        <label>Students who ate
          <input type="number" min="0" max={meal.expectedAttendance ? undefined : undefined} required value={attendance}
                 onChange={(e) => setAttendance(e.target.value)} />
        </label>
        <label>Plate waste, all bins (kg)
          <input type="number" min="0" step="0.01" required value={wasteKg} onChange={(e) => setWasteKg(e.target.value)} />
        </label>
      </div>
      <fieldset className="portions">
        <legend>Portions served</legend>
        {items.map((i) => (
          <label key={i.id}>
            {prettyDish(i.dishName)}
            <input type="number" min="0" required value={portions[i.id]}
                   onChange={(e) => setPortions({ ...portions, [i.id]: e.target.value })} />
          </label>
        ))}
      </fieldset>
      <div className="serve-row">
        <label>Entered by<input value={who} required maxLength={100} onChange={(e) => setWho(e.target.value)} placeholder="Your name" /></label>
        {withReason && (
          <label className="grow">What was wrong with the first entry?
            <input value={reason} required maxLength={500} onChange={(e) => setReason(e.target.value)}
                   placeholder="For example: scale was not zeroed" />
          </label>
        )}
        <button className="btn primary" disabled={busy}>{busy ? "Saving…" : submitLabel}</button>
      </div>
      {error && <pre className="banner error">{errorText(error)}</pre>}
    </form>
  );
}
'@

W "..\frontend\src\components\PlanMenu.jsx" @'
import { useEffect, useState } from "react";
import { api } from "../api.js";
import { errorText } from "../format.js";
import { prettyDish } from "./Counter.jsx";

/** Choose a dish for each counter slot and the expected head count, then save the menu. */
export default function PlanMenu({ meal, semester, onSaved }) {
  const slots = [...semester.slots].sort((a, b) => a.slotIndex - b.slotIndex);
  const [dishes, setDishes] = useState([]);
  const [choice, setChoice] = useState(() => {
    const c = {};
    for (const it of meal.items || []) c[it.standardSlot] = it.dishId;
    return c;
  });
  const [expected, setExpected] = useState(meal.expectedAttendance || Math.round(semester.enrolledStudents * 0.8));
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState(null);

  useEffect(() => {
    api.dishes().then((list) => setDishes([...list].sort((a, b) => a.name.localeCompare(b.name)))).catch(setError);
  }, []);

  async function save(e) {
    e.preventDefault();
    setBusy(true);
    setError(null);
    try {
      const items = slots
        .filter((s) => choice[s.slotIndex])
        .map((s) => ({ dishId: choice[s.slotIndex], role: s.eligibleSlot ? "ELIGIBLE" : "FIXED", standardSlot: s.slotIndex }));
      await api.plan(meal.id, { expectedAttendance: Number(expected), items });
      onSaved();
    } catch (err) {
      setError(err);
    } finally {
      setBusy(false);
    }
  }

  return (
    <form className="step-body" onSubmit={save}>
      <p className="hint">
        Put the dishes in their usual order. Slot 1 is what students reach first. Curries and mains go in the
        counter slots; staples like rice and tea go in the fixed slots, which never move.
      </p>
      <div className="plan-grid">
        {slots.map((s) => (
          <label key={s.slotIndex}>
            {s.eligibleSlot ? `Slot ${s.slotIndex}` : `Fixed slot ${s.slotIndex}`}
            <select value={choice[s.slotIndex] || ""}
                    onChange={(e) => setChoice({ ...choice, [s.slotIndex]: e.target.value })}>
              <option value="">{s.eligibleSlot ? "Choose a dish" : "Nothing here"}</option>
              {dishes.filter((d) => d.eligibleByDefault === s.eligibleSlot || !s.eligibleSlot).map((d) => (
                <option key={d.id} value={d.id}>{prettyDish(d.name)} ({Number(d.carbonKgPerServing).toFixed(2)} kg)</option>
              ))}
            </select>
          </label>
        ))}
        <label>
          Expected students
          <input type="number" min="0" max={semester.enrolledStudents} value={expected}
                 onChange={(e) => setExpected(e.target.value)} />
        </label>
      </div>
      {!dishes.length && !error && <p className="hint">No dishes in the catalogue yet. Add dishes through the API or import a menu CSV.</p>}
      {error && <pre className="banner error">{errorText(error)}</pre>}
      <button className="btn primary" disabled={busy}>{busy ? "Saving…" : "Save menu"}</button>
    </form>
  );
}
'@


Write-Host ""
Write-Host "Done. Backend: mvn clean test (expect 58 tests). Frontend: cd ..\frontend; npm install; npm run dev"
