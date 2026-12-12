# create_6d.ps1 - M6d: CSV import (menus, observations) for LIVE semesters, and observation corrections
# that re-evaluate the corrected meal and every later meal (rewards, safety events, cooldowns, forced P0).
# Put this file in C:\Games\sustainable-dining\backend and run:
#   powershell -ExecutionPolicy Bypass -File .\create_6d.ps1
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

W "src\main\resources\db\migration\V3__observation_correction_reason.sql" @'
-- V3: corrections. A corrected observation is a new revision and must say why; the first revision has no reason.
ALTER TABLE observation ADD COLUMN correction_reason text;
ALTER TABLE observation ADD CONSTRAINT chk_observation_correction_reason
    CHECK ((revision = 1) = (correction_reason IS NULL));
'@

W "$main\workflow\Observation.java" @'
package com.sustainabledining.workflow;

import com.sustainabledining.meal.MealPeriod;
import com.sustainabledining.meal.MenuItem;
import jakarta.persistence.*;
import java.math.BigDecimal;
import java.time.OffsetDateTime;
import java.util.ArrayList;
import java.util.List;
import java.util.UUID;

/** What a manager can observe after a meal. Per-dish waste stays null unless genuinely measured. */
@Entity
@Table(name = "observation")
public class Observation {
    @Id
    @GeneratedValue(strategy = GenerationType.UUID)
    private UUID id;

    @ManyToOne(fetch = FetchType.LAZY, optional = false)
    @JoinColumn(name = "meal_id", nullable = false)
    private MealPeriod meal;

    @Column(nullable = false)
    private int revision;

    @Column(name = "actual_attendance", nullable = false)
    private int actualAttendance;

    @Column(name = "aggregate_waste_g", nullable = false, precision = 12, scale = 2)
    private BigDecimal aggregateWasteG;

    @Column(nullable = false, length = 10)
    private String source;

    @Column(name = "entered_by", nullable = false, length = 100)
    private String enteredBy;

    /** Why this revision replaced the previous one (null for the first revision). */
    @Column(name = "correction_reason")
    private String correctionReason;

    @Column(name = "created_at", nullable = false, updatable = false)
    private OffsetDateTime createdAt;

    @OneToMany(mappedBy = "observation", cascade = CascadeType.ALL, orphanRemoval = true)
    private List<ItemOutcome> items = new ArrayList<>();

    protected Observation() {}

    public Observation(MealPeriod meal, int revision, int actualAttendance, BigDecimal aggregateWasteG, String source,
                       String enteredBy) {
        this.meal = meal;
        this.revision = revision;
        this.actualAttendance = actualAttendance;
        this.aggregateWasteG = aggregateWasteG;
        this.source = source;
        this.enteredBy = enteredBy;
    }

    public Observation(MealPeriod meal, int revision, int actualAttendance, BigDecimal aggregateWasteG, String source,
                       String enteredBy, String correctionReason) {
        this(meal, revision, actualAttendance, aggregateWasteG, source, enteredBy);
        this.correctionReason = correctionReason;
    }

    @PrePersist
    void onCreate() { createdAt = OffsetDateTime.now(); }

    public void addItem(MenuItem menuItem, int portionsTaken, BigDecimal wasteG) {
        items.add(new ItemOutcome(this, menuItem, portionsTaken, wasteG));
    }

    public UUID getId() { return id; }
    public MealPeriod getMeal() { return meal; }
    public int getRevision() { return revision; }
    public int getActualAttendance() { return actualAttendance; }
    public BigDecimal getAggregateWasteG() { return aggregateWasteG; }
    public String getSource() { return source; }
    public String getEnteredBy() { return enteredBy; }
    public String getCorrectionReason() { return correctionReason; }
    public OffsetDateTime getCreatedAt() { return createdAt; }
    public List<ItemOutcome> getItems() { return items; }
}
'@

W "$main\workflow\MealMetrics.java" @'
package com.sustainabledining.workflow;

import com.sustainabledining.config.ExperimentConfig;
import com.sustainabledining.meal.MealPeriod;
import jakarta.persistence.*;
import java.time.OffsetDateTime;
import java.util.Map;
import java.util.UUID;

/** Metrics and reward computed by the ML service's /evaluate. Derived data: never edited by hand. */
@Entity
@Table(name = "meal_metrics")
public class MealMetrics {
    @Id
    @GeneratedValue(strategy = GenerationType.UUID)
    private UUID id;

    @ManyToOne(fetch = FetchType.LAZY, optional = false)
    @JoinColumn(name = "meal_id", nullable = false)
    private MealPeriod meal;

    @ManyToOne(fetch = FetchType.LAZY, optional = false)
    @JoinColumn(name = "observation_id", nullable = false)
    private Observation observation;

    @Column(name = "carbon_per_attendee") private Double carbonPerAttendee;
    @Column(name = "waste_g_per_attendee") private Double wasteGPerAttendee;
    @Column(name = "log_waste") private Double logWaste;
    @Column(name = "eligible_uptake") private Double eligibleUptake;
    @Column(name = "total_portions_per_attendee") private Double totalPortionsPerAttendee;
    @Column(name = "c_ref") private Double cRef;
    @Column(name = "w_ref") private Double wRef;
    @Column(name = "uptake_ref") private Double uptakeRef;
    @Column(name = "z_c") private Double zC;
    @Column(name = "z_w") private Double zW;
    @Column(name = "reward_unclipped") private Double rewardUnclipped;
    @Column(name = "reward") private Double reward;

    @Column(name = "learner_update", nullable = false)
    private boolean learnerUpdate;

    @Column(name = "reference_model_id")
    private UUID referenceModelId;

    @ManyToOne(fetch = FetchType.LAZY, optional = false)
    @JoinColumn(name = "config_id", nullable = false)
    private ExperimentConfig config;

    @Column(nullable = false)
    private boolean superseded;

    @Column(name = "created_at", nullable = false, updatable = false)
    private OffsetDateTime createdAt;

    protected MealMetrics() {}

    public MealMetrics(MealPeriod meal, Observation observation, Map<String, Object> m, boolean learnerUpdate,
                       UUID referenceModelId, ExperimentConfig config) {
        this.meal = meal;
        this.observation = observation;
        this.carbonPerAttendee = Payloads.dblOrNull(m.get("carbon_per_attendee"));
        this.wasteGPerAttendee = Payloads.dblOrNull(m.get("waste_g_per_attendee"));
        this.logWaste = Payloads.dblOrNull(m.get("log_waste"));
        this.eligibleUptake = Payloads.dblOrNull(m.get("eligible_uptake"));
        this.totalPortionsPerAttendee = Payloads.dblOrNull(m.get("total_portions_per_attendee"));
        this.cRef = Payloads.dblOrNull(m.get("c_ref"));
        this.wRef = Payloads.dblOrNull(m.get("w_ref"));
        this.uptakeRef = Payloads.dblOrNull(m.get("uptake_ref"));
        this.zC = Payloads.dblOrNull(m.get("z_c"));
        this.zW = Payloads.dblOrNull(m.get("z_w"));
        this.rewardUnclipped = Payloads.dblOrNull(m.get("reward_unclipped"));
        this.reward = Payloads.dblOrNull(m.get("reward"));
        this.learnerUpdate = learnerUpdate;
        this.referenceModelId = referenceModelId;
        this.config = config;
    }

    @PrePersist
    void onCreate() { createdAt = OffsetDateTime.now(); }

    /** Replaced by a re-evaluation after a correction. The row is kept for the audit trail. */
    public void supersede() { this.superseded = true; }

    public UUID getId() { return id; }
    public boolean isSuperseded() { return superseded; }
    public Observation getObservation() { return observation; }
    public MealPeriod getMeal() { return meal; }
    public Double getCarbonPerAttendee() { return carbonPerAttendee; }
    public Double getWasteGPerAttendee() { return wasteGPerAttendee; }
    public Double getLogWaste() { return logWaste; }
    public Double getEligibleUptake() { return eligibleUptake; }
    public Double getUptakeRef() { return uptakeRef; }
    public Double getReward() { return reward; }
    public boolean isLearnerUpdate() { return learnerUpdate; }
}
'@

W "$main\workflow\SafetyEvent.java" @'
package com.sustainabledining.workflow;

import com.sustainabledining.meal.MealPeriod;
import jakarta.persistence.*;
import java.time.OffsetDateTime;
import java.util.List;
import java.util.UUID;
import org.hibernate.annotations.JdbcTypeCode;
import org.hibernate.type.SqlTypes;

@Entity
@Table(name = "safety_event")
public class SafetyEvent {
    @Id
    @GeneratedValue(strategy = GenerationType.UUID)
    private UUID id;

    @ManyToOne(fetch = FetchType.LAZY, optional = false)
    @JoinColumn(name = "meal_id", nullable = false)
    private MealPeriod meal;

    @Column(nullable = false, length = 20)
    private String rule;

    @Column(name = "observed_value", nullable = false)
    private double observedValue;

    @Column(nullable = false)
    private double threshold;

    @Column(nullable = false, length = 12)
    private String action;

    @JdbcTypeCode(SqlTypes.JSON)
    @Column(name = "cooldown_labels", nullable = false, columnDefinition = "jsonb")
    private List<String> cooldownLabels;

    @Column(name = "acknowledged_by", length = 100)
    private String acknowledgedBy;

    @Column(name = "acknowledged_at")
    private OffsetDateTime acknowledgedAt;

    @Column(nullable = false)
    private boolean superseded;

    @Column(name = "created_at", nullable = false, updatable = false)
    private OffsetDateTime createdAt;

    protected SafetyEvent() {}

    public SafetyEvent(MealPeriod meal, String rule, double observedValue, double threshold, String action,
                       List<String> cooldownLabels) {
        this.meal = meal;
        this.rule = rule;
        this.observedValue = observedValue;
        this.threshold = threshold;
        this.action = action;
        this.cooldownLabels = cooldownLabels;
    }

    @PrePersist
    void onCreate() { createdAt = OffsetDateTime.now(); }

    public void acknowledge(String by) {
        this.acknowledgedBy = by;
        this.acknowledgedAt = OffsetDateTime.now();
    }

    /** Replaced by a re-evaluation after a correction. The row is kept for the audit trail. */
    public void supersede() { this.superseded = true; }

    public UUID getId() { return id; }
    public boolean isSuperseded() { return superseded; }
    public MealPeriod getMeal() { return meal; }
    public String getRule() { return rule; }
    public double getObservedValue() { return observedValue; }
    public double getThreshold() { return threshold; }
    public String getAction() { return action; }
    public List<String> getCooldownLabels() { return cooldownLabels; }
    public String getAcknowledgedBy() { return acknowledgedBy; }
    public OffsetDateTime getAcknowledgedAt() { return acknowledgedAt; }
}
'@

W "$main\workflow\ObservationRepository.java" @'
package com.sustainabledining.workflow;

import java.util.List;
import java.util.Optional;
import java.util.UUID;
import org.springframework.data.jpa.repository.JpaRepository;

public interface ObservationRepository extends JpaRepository<Observation, UUID> {
    Optional<Observation> findFirstByMealIdOrderByRevisionDesc(UUID mealId);
    List<Observation> findByMealIdOrderByRevisionAsc(UUID mealId);
}
'@

W "$main\workflow\CooldownRepository.java" @'
package com.sustainabledining.workflow;

import com.sustainabledining.meal.MealType;
import java.util.List;
import java.util.Optional;
import java.util.UUID;
import org.springframework.data.jpa.repository.JpaRepository;

public interface CooldownRepository extends JpaRepository<Cooldown, UUID> {
    List<Cooldown> findBySemesterId(UUID semesterId);
    List<Cooldown> findBySemesterIdAndRemainingOccurrencesGreaterThan(UUID semesterId, int remaining);
    List<Cooldown> findBySemesterIdAndMealTypeAndRemainingOccurrencesGreaterThan(UUID semesterId, MealType mealType,
                                                                                 int remaining);
    Optional<Cooldown> findBySemesterIdAndPolicyLabelAndMealType(UUID semesterId, String policyLabel, MealType mealType);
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

W "$main\workflow\WorkflowDtos.java" @'
package com.sustainabledining.workflow;

import com.sustainabledining.meal.EvalStatus;
import com.sustainabledining.meal.MealState;
import com.sustainabledining.meal.MealType;
import jakarta.validation.Valid;
import jakarta.validation.constraints.*;
import java.math.BigDecimal;
import java.time.OffsetDateTime;
import java.util.List;
import java.util.UUID;

public final class WorkflowDtos {
    private WorkflowDtos() {}

    /** candidateId null = accept the recommendation. A different candidate needs an overrideReason. */
    public record DeployRequest(UUID candidateId, @NotBlank @Size(max = 100) String deployedBy, String overrideReason) {}

    public record ObservedItem(@NotNull UUID menuItemId, @NotNull @Min(0) Integer portionsTaken,
                               @DecimalMin("0.0") BigDecimal wasteG) {}

    public record ObservationRequest(@NotNull @Min(0) Integer actualAttendance,
                                     @NotNull @DecimalMin("0.0") BigDecimal aggregateWasteG,
                                     @NotEmpty @Valid List<ObservedItem> items,
                                     @NotBlank @Size(max = 100) String enteredBy) {}

    public record AcknowledgeRequest(@NotBlank @Size(max = 100) String by) {}

    public record CandidateView(UUID id, List<String> dishOrder, List<String> labels, double d, double m,
                                Double predMean, Double bonus, Double ucbScore, boolean excludedByCooldown,
                                boolean recommended) {}

    public record RecommendationView(UUID mealId, int mealIndex, MealState state, String source, String reasonCode,
                                     UUID recommendedCandidateId, int learnerLogLength,
                                     List<CandidateView> candidates) {}

    public record DeploymentView(UUID mealId, int mealIndex, MealState state, UUID candidateId, List<String> labels,
                                 boolean override, String overrideReason) {}

    public record SafetyEventView(UUID id, int mealIndex, String rule, double observedValue, double threshold,
                                  String action, List<String> cooldownLabels, String acknowledgedBy) {}

    public record EvaluationView(UUID mealId, int mealIndex, MealState state, EvalStatus evalStatus,
                                 List<String> deployedLabels, Double reward, Double carbonPerAttendee,
                                 Double wasteGPerAttendee, Double eligibleUptake, boolean learnerUpdate,
                                 List<SafetyEventView> safetyEvents, boolean referenceFitted) {}

    public record ReferenceView(UUID id, String version) {}

    /** A corrected observation for an EVALUATED meal. The reason is stored with the new revision. */
    public record CorrectionRequest(@NotNull @Min(0) Integer actualAttendance,
                                    @NotNull @DecimalMin("0.0") BigDecimal aggregateWasteG,
                                    @NotEmpty @Valid List<ObservedItem> items,
                                    @NotBlank @Size(max = 100) String enteredBy,
                                    @NotBlank @Size(max = 500) String reason) {}

    /** One re-evaluated meal whose reward or safety events changed. */
    public record ReplayChange(int mealIndex, MealType mealType, Double rewardBefore, Double rewardAfter,
                               List<String> safetyRulesBefore, List<String> safetyRulesAfter) {}

    public record CooldownView(String policyLabel, MealType mealType, int remainingOccurrences) {}

    public record CorrectionView(UUID mealId, int mealIndex, int revision, String reason, int replayedMeals,
                                 List<ReplayChange> changes, List<CooldownView> activeCooldowns,
                                 List<Integer> forcedP0Meals, boolean referenceFitted) {}

    public record ObservationView(UUID id, int revision, int actualAttendance, BigDecimal aggregateWasteG,
                                  String source, String enteredBy, String correctionReason, OffsetDateTime createdAt,
                                  boolean current) {}
}
'@

W "$main\workflow\WorkflowService.java" @'
package com.sustainabledining.workflow;

import com.sustainabledining.common.ApiError;
import com.sustainabledining.common.ApiException;
import com.sustainabledining.config.ConfigView;
import com.sustainabledining.integration.MlGateway;
import com.sustainabledining.meal.*;
import com.sustainabledining.semester.Semester;
import com.sustainabledining.semester.SemesterRepository;
import com.sustainabledining.semester.ServingSlotRepository;
import com.sustainabledining.workflow.WorkflowDtos.*;
import java.util.*;
import org.slf4j.Logger;
import org.slf4j.LoggerFactory;
import org.springframework.data.domain.PageRequest;
import org.springframework.http.HttpStatus;
import org.springframework.stereotype.Service;
import org.springframework.transaction.annotation.Transactional;

/**
 * The meal workflow: recommend -> deploy -> observe -> evaluate. Every step stores its result and moves the
 * meal exactly one state forward. All learning logic lives in the Python ML service; this class assembles the
 * contract payloads from the database (mirroring python/eval_harness/runner.py) and stores what comes back.
 */
@Service
@Transactional
public class WorkflowService {
    private static final Logger log = LoggerFactory.getLogger(WorkflowService.class);
    /** Same weekly refit schedule as the harness, so demo runs reproduce harness results. */
    static final int FORECAST_REFIT_EVERY = 21;

    private final MealPeriodRepository meals;
    private final MealService mealService;
    private final SemesterRepository semesters;
    private final ServingSlotRepository slots;
    private final CandidateLayoutRepository candidates;
    private final RecommendationRepository recommendations;
    private final DeploymentRepository deployments;
    private final ObservationRepository observations;
    private final MealMetricsRepository metrics;
    private final SafetyEventRepository events;
    private final CooldownRepository cooldowns;
    private final ForecastRecordRepository forecasts;
    private final ReferenceModelRepository references;
    private final CatalogueContext catalogue;
    private final MlGateway ml;

    public WorkflowService(MealPeriodRepository meals, MealService mealService, SemesterRepository semesters,
                           ServingSlotRepository slots, CandidateLayoutRepository candidates,
                           RecommendationRepository recommendations, DeploymentRepository deployments,
                           ObservationRepository observations, MealMetricsRepository metrics,
                           SafetyEventRepository events, CooldownRepository cooldowns,
                           ForecastRecordRepository forecasts, ReferenceModelRepository references,
                           CatalogueContext catalogue, MlGateway ml) {
        this.meals = meals;
        this.mealService = mealService;
        this.semesters = semesters;
        this.slots = slots;
        this.candidates = candidates;
        this.recommendations = recommendations;
        this.deployments = deployments;
        this.observations = observations;
        this.metrics = metrics;
        this.events = events;
        this.cooldowns = cooldowns;
        this.forecasts = forecasts;
        this.references = references;
        this.catalogue = catalogue;
        this.ml = ml;
    }

    // ------------------------------------------------------------------ recommend
    public RecommendationView recommend(UUID mealId) {
        MealPeriod meal = mealService.load(mealId);
        if (meal.getState() != MealState.PLANNED) {
            throw ApiException.conflict("NOT_RECOMMENDABLE",
                    "meal " + meal.getMealIndex() + " is " + meal.getState() + "; only PLANNED meals can be recommended");
        }
        mealService.assertEarlierMealsEvaluated(meal);
        if (meal.getMenuItems().isEmpty()) {
            throw ApiException.unprocessable("MENU_REQUIRED", "plan the menu before asking for a recommendation");
        }
        Semester semester = meal.getSemester();
        ConfigView cfg = new ConfigView(semester.getConfig().getBody());
        Optional<ReferenceModelEntity> reference = references.findBySemesterId(semester.getId());
        if (meal.getPhase() != Phase.BASELINE && reference.isEmpty()) {
            throw ApiException.conflict("REFERENCE_NOT_FITTED", "the baseline reference has not been fitted yet; "
                    + "call POST /api/semesters/" + semester.getId() + "/reference/fit");
        }

        Map<String, Object> req = new LinkedHashMap<>();
        req.put("config", semester.getConfig().getBody());
        req.put("phase", meal.getPhase().name());
        req.put("meal", Payloads.meal(meal));
        req.put("menu_items", Payloads.menuItems(meal));
        req.put("slots", Payloads.slots(slots.findBySemesterIdOrderBySlotIndexAsc(semester.getId())));
        req.put("forecast", meal.getPhase() == Phase.BASELINE ? List.of() : runForecast(meal));
        req.put("learner_log", learnerLog(meal));
        req.put("exposure_history", exposureHistory(meal, cfg.getInt("features.exposure_window_meals")));
        req.put("active_cooldowns", activeCooldowns(semester));
        req.put("warmup_cursor", (int) meals.countBySemesterIdAndPhaseAndMealTypeAndMealIndexLessThan(
                semester.getId(), Phase.WARMUP, meal.getMealType(), meal.getMealIndex()));
        req.put("force_p0", meal.isForceP0());
        req.put("catalogue_median_carbon_score", catalogue.median(semester));

        Map<String, Object> resp = ml.recommend(req);
        String chosenHash = String.valueOf(resp.get("chosen_hash"));
        CandidateLayout chosen = null;
        for (Object o : (List<?>) resp.get("candidates")) {
            Map<?, ?> c = (Map<?, ?>) o;
            CandidateLayout layout = candidates.save(new CandidateLayout(meal, Payloads.strings(c.get("ordering")),
                    String.valueOf(c.get("ordering_hash")), Payloads.strings(c.get("generating_labels")),
                    Payloads.dbl(c.get("d")), Payloads.dbl(c.get("m")), Payloads.doubles(c.get("phi")),
                    Payloads.dblOrNull(c.get("pred_mean")), Payloads.dblOrNull(c.get("bonus")),
                    Payloads.dblOrNull(c.get("ucb_score")), Boolean.TRUE.equals(c.get("excluded_by_cooldown"))));
            if (layout.getOrderingHash().equals(chosenHash)) {
                chosen = layout;
            }
        }
        if (chosen == null) {
            throw new ApiException(HttpStatus.BAD_GATEWAY, "ML_SERVICE_ERROR",
                    "the chosen layout is not among the returned candidates", List.of());
        }
        recommendations.save(new Recommendation(meal, chosen, String.valueOf(resp.get("source")),
                String.valueOf(resp.get("reason_code")), semester.getConfig(),
                reference.map(ReferenceModelEntity::getId).orElse(null),
                ((Number) resp.get("learner_log_length")).intValue()));
        meal.transitionTo(MealState.RECOMMENDED);
        return recommendationView(meal);
    }

    @Transactional(readOnly = true)
    public RecommendationView getRecommendation(UUID mealId) {
        MealPeriod meal = mealService.load(mealId);
        if (recommendations.findByMealIdAndSupersededFalse(mealId).isEmpty()) {
            throw ApiException.notFound("recommendation for meal", mealId);
        }
        return recommendationView(meal);
    }

    // ------------------------------------------------------------------ deploy
    public DeploymentView deploy(UUID mealId, DeployRequest request) {
        MealPeriod meal = mealService.load(mealId);
        if (meal.getState() != MealState.RECOMMENDED) {
            throw ApiException.conflict("NOT_DEPLOYABLE",
                    "meal " + meal.getMealIndex() + " is " + meal.getState() + "; only RECOMMENDED meals can be deployed");
        }
        Recommendation rec = recommendations.findByMealIdAndSupersededFalse(mealId)
                .orElseThrow(() -> ApiException.notFound("recommendation for meal", mealId));
        CandidateLayout candidate = rec.getCandidate();
        if (request.candidateId() != null) {
            candidate = candidates.findById(request.candidateId())
                    .filter(c -> c.getMeal().getId().equals(mealId) && !c.isSuperseded())
                    .orElseThrow(() -> ApiException.unprocessable("UNKNOWN_CANDIDATE",
                            "candidate " + request.candidateId() + " is not a layout of this meal"));
        }
        if (candidate.isExcludedByCooldown()) {
            throw ApiException.unprocessable("CANDIDATE_IN_COOLDOWN",
                    "this layout is blocked by a safety cooldown for this meal type");
        }
        boolean override = !candidate.getId().equals(rec.getCandidate().getId());
        String reason = request.overrideReason() == null ? null : request.overrideReason().trim();
        if (override && (reason == null || reason.isEmpty())) {
            throw ApiException.unprocessable("OVERRIDE_REASON_REQUIRED",
                    "deploying a layout other than the recommendation needs an overrideReason");
        }
        Deployment deployment = deployments.save(new Deployment(meal, rec, candidate, request.deployedBy().trim(),
                override ? reason : null));
        meal.transitionTo(MealState.DEPLOYED);
        return new DeploymentView(mealId, meal.getMealIndex(), meal.getState(), candidate.getId(),
                candidate.getGeneratingLabels(), deployment.isOverride(), deployment.getOverrideReason());
    }

    @Transactional(readOnly = true)
    public List<String> deployedOrdering(UUID mealId) {
        return new ArrayList<>(deployments.findByMealIdAndSupersededFalse(mealId)
                .orElseThrow(() -> ApiException.notFound("deployment for meal", mealId))
                .getCandidate().getOrdering());
    }

    // ------------------------------------------------------------------ observe
    public void observe(UUID mealId, ObservationRequest request, String source) {
        MealPeriod meal = mealService.load(mealId);
        if (meal.getState() != MealState.DEPLOYED) {
            throw ApiException.conflict("NOT_OBSERVABLE",
                    "meal " + meal.getMealIndex() + " is " + meal.getState() + "; only DEPLOYED meals can be observed");
        }
        observations.save(buildObservation(meal, 1, request, source, null));
        meal.transitionTo(MealState.OBSERVED);
    }

    /** Validates an observation against the meal's menu and builds it (not saved). Also used by corrections. */
    public Observation buildObservation(MealPeriod meal, int revision, ObservationRequest request, String source,
                                        String correctionReason) {
        List<ApiError.Detail> errors = new ArrayList<>();
        if (request.actualAttendance() > meal.getSemester().getEnrolledStudents()) {
            errors.add(new ApiError.Detail("actualAttendance", "cannot exceed enrolled students"));
        }
        Map<UUID, MenuItem> menu = new HashMap<>();
        meal.getMenuItems().forEach(i -> menu.put(i.getId(), i));
        Set<UUID> seen = new HashSet<>();
        for (int i = 0; i < request.items().size(); i++) {
            ObservedItem item = request.items().get(i);
            if (!menu.containsKey(item.menuItemId())) {
                errors.add(new ApiError.Detail("items[" + i + "].menuItemId", "not an item on this meal's menu"));
            } else if (!seen.add(item.menuItemId())) {
                errors.add(new ApiError.Detail("items[" + i + "].menuItemId", "item reported twice"));
            }
        }
        for (UUID id : menu.keySet()) {
            if (!seen.contains(id)) {
                errors.add(new ApiError.Detail("items", "missing outcome for " + menu.get(id).getDish().getName()));
            }
        }
        if (!errors.isEmpty()) {
            throw new ApiException(HttpStatus.UNPROCESSABLE_ENTITY, "INVALID_OBSERVATION",
                    "the observation must report every menu item exactly once", errors);
        }
        Observation obs = new Observation(meal, revision, request.actualAttendance(), request.aggregateWasteG(), source,
                request.enteredBy().trim(), correctionReason);
        for (ObservedItem item : request.items()) {
            obs.addItem(menu.get(item.menuItemId()), item.portionsTaken(), item.wasteG());
        }
        return obs;
    }

    // ------------------------------------------------------------------ evaluate
    /** What one /evaluate call produced and stored for a meal. */
    public record Evaluated(Deployment deployment, MealMetrics metrics, List<SafetyEvent> events, EvalStatus status,
                            boolean forceP0Next) {}

    public EvaluationView evaluate(UUID mealId) {
        MealPeriod meal = mealService.load(mealId);
        if (meal.getState() != MealState.OBSERVED) {
            throw ApiException.conflict("NOT_EVALUABLE",
                    "meal " + meal.getMealIndex() + " is " + meal.getState() + "; only OBSERVED meals can be evaluated");
        }
        Semester semester = meal.getSemester();
        ConfigView cfg = new ConfigView(semester.getConfig().getBody());
        Evaluated ev = computeEvaluation(meal);

        // Safety bookkeeping, in the same order as the harness.
        if (ev.status() != EvalStatus.EXCLUDED_ZERO_ATTENDANCE) {
            for (Cooldown c : cooldowns.findBySemesterIdAndMealTypeAndRemainingOccurrencesGreaterThan(
                    semester.getId(), meal.getMealType(), 0)) {
                c.decrement();
            }
            int occurrences = cfg.getInt("safety.cooldown_occurrences");
            for (SafetyEvent e : ev.events()) {
                for (String label : e.getCooldownLabels()) {
                    Cooldown c = cooldowns.findBySemesterIdAndPolicyLabelAndMealType(semester.getId(), label,
                            meal.getMealType()).orElseGet(() -> new Cooldown(semester, label, meal.getMealType()));
                    c.reset(occurrences, e);
                    cooldowns.save(c);
                }
            }
            if (ev.forceP0Next()) {
                nextSameType(meal).ifPresent(n -> n.setForceP0(true));
            }
        } else if (meal.isForceP0()) {
            nextSameType(meal).ifPresent(n -> n.setForceP0(true));   // a skipped meal does not consume the rollback
        }
        meal.transitionTo(MealState.EVALUATED);

        boolean fitted = references.findBySemesterId(semester.getId()).isPresent();
        if (meal.getPhase() == Phase.BASELINE && isLastBaselineMeal(meal)) {
            fitted = tryFitReference(semester);
        }
        return evaluationView(meal, ev.deployment(), ev.metrics(), ev.events(), fitted);
    }

    /**
     * Calls /evaluate for the meal's latest observation and stores the metrics, safety events and eval status.
     * Does not touch cooldowns, forced P0 or the meal state; the caller does that. Also used to replay meals
     * after a correction, so any previous active metrics and events must already be superseded.
     */
    @SuppressWarnings("unchecked")
    public Evaluated computeEvaluation(MealPeriod meal) {
        Semester semester = meal.getSemester();
        ConfigView cfg = new ConfigView(semester.getConfig().getBody());
        Deployment dep = deployments.findByMealIdAndSupersededFalse(meal.getId()).orElseThrow();
        Observation obs = observations.findFirstByMealIdOrderByRevisionDesc(meal.getId()).orElseThrow();
        Optional<ReferenceModelEntity> reference = references.findBySemesterId(semester.getId());
        int histLen = cfg.getInt("safety.waste_sustained_window") - 1;

        Map<String, Object> deployed = new LinkedHashMap<>();
        deployed.put("ordering_hash", dep.getCandidate().getOrderingHash());
        deployed.put("generating_labels", dep.getCandidate().getGeneratingLabels());
        deployed.put("phi", dep.getCandidate().getPhi());

        Map<String, Object> req = new LinkedHashMap<>();
        req.put("config", semester.getConfig().getBody());
        req.put("meal", Payloads.meal(meal));
        req.put("menu_items", Payloads.menuItems(meal));
        req.put("deployed_candidate", deployed);
        req.put("observation", Payloads.observation(obs));
        req.put("reference_model", reference.map(ReferenceModelEntity::getBody).orElse(null));
        req.put("same_type_history", histLen > 0 ? sameTypeHistory(meal, histLen) : List.of());

        Map<String, Object> resp = ml.evaluate(req);
        EvalStatus status = EvalStatus.valueOf(String.valueOf(resp.get("eval_status")));
        boolean learnerUpdate = Boolean.TRUE.equals(resp.get("learner_update"));
        MealMetrics mm = metrics.save(new MealMetrics(meal, obs, (Map<String, Object>) resp.get("metrics"),
                learnerUpdate, reference.map(ReferenceModelEntity::getId).orElse(null), semester.getConfig()));
        meal.setEvalStatus(status);

        List<SafetyEvent> saved = new ArrayList<>();
        for (Object o : (List<?>) resp.get("safety_events")) {
            Map<?, ?> e = (Map<?, ?>) o;
            saved.add(events.save(new SafetyEvent(meal, String.valueOf(e.get("rule")), Payloads.dbl(e.get("observed_value")),
                    Payloads.dbl(e.get("threshold")), String.valueOf(e.get("action")),
                    Payloads.strings(e.get("cooldown_labels")))));
        }
        return new Evaluated(dep, mm, saved, status, Boolean.TRUE.equals(resp.get("force_p0_next")));
    }

    /** Fits the frozen reference if it is missing. A rejected fit is logged, not thrown (retry via the endpoint). */
    public boolean tryFitReference(Semester semester) {
        try {
            doFitReference(semester);
            return true;
        } catch (ApiException e) {
            log.warn("Reference fit after the baseline failed ({}); retry with POST /api/semesters/{}/reference/fit",
                    e.getMessage(), semester.getId());
            return false;
        }
    }

    // ------------------------------------------------------------------ reference
    public ReferenceView fitReference(UUID semesterId) {
        Semester semester = semesters.findById(semesterId).orElseThrow(() -> ApiException.notFound("semester", semesterId));
        ReferenceModelEntity ref = doFitReference(semester);
        return new ReferenceView(ref.getId(), ref.getVersion());
    }

    @SuppressWarnings("unchecked")
    private ReferenceModelEntity doFitReference(Semester semester) {
        Optional<ReferenceModelEntity> existing = references.findBySemesterId(semester.getId());
        if (existing.isPresent()) {
            return existing.get();   // frozen: fitted once per semester
        }
        List<MealPeriod> baseline = meals.findBySemesterIdAndPhaseOrderByMealIndexAsc(semester.getId(), Phase.BASELINE);
        List<Map<String, Object>> baselineMeals = new ArrayList<>();
        for (MealPeriod m : baseline) {
            if (m.getState() != MealState.EVALUATED) {
                throw ApiException.conflict("BASELINE_INCOMPLETE", "baseline meal " + m.getMealIndex() + " is not EVALUATED");
            }
            Map<String, Object> bm = new LinkedHashMap<>();
            bm.put("meal", Payloads.meal(m));
            bm.put("menu_items", Payloads.menuItems(m));
            bm.put("observation", Payloads.observation(observations.findFirstByMealIdOrderByRevisionDesc(m.getId()).orElseThrow()));
            baselineMeals.add(bm);
        }
        Map<String, Object> req = new LinkedHashMap<>();
        req.put("config", semester.getConfig().getBody());
        req.put("baseline_meals", baselineMeals);
        Map<String, Object> resp = ml.fitReference(req);
        if (!"FITTED".equals(resp.get("status"))) {
            List<ApiError.Detail> details = new ArrayList<>();
            for (Object o : (List<?>) resp.getOrDefault("missing_coverage", List.of())) {
                Map<?, ?> g = (Map<?, ?>) o;
                details.add(new ApiError.Detail("dish " + g.get("dish_id"), g.get("meal_type") + ": seen "
                        + g.get("appearances") + " time(s), need " + g.get("required")));
            }
            throw new ApiException(HttpStatus.UNPROCESSABLE_ENTITY, "REFERENCE_FIT_REJECTED",
                    "every dish must appear enough times per meal type during the baseline", details);
        }
        Map<String, Object> body = (Map<String, Object>) resp.get("reference_model");
        ReferenceModelEntity ref = references.save(new ReferenceModelEntity(semester, String.valueOf(body.get("version")), body));
        semester.setReferenceModelId(ref.getId());
        return ref;
    }

    // ------------------------------------------------------------------ safety events
    @Transactional(readOnly = true)
    public List<SafetyEventView> safetyEvents(UUID semesterId, boolean unacknowledgedOnly) {
        List<SafetyEvent> list = unacknowledgedOnly
                ? events.findByMealSemesterIdAndSupersededFalseAndAcknowledgedAtIsNullOrderByCreatedAtAsc(semesterId)
                : events.findByMealSemesterIdAndSupersededFalseOrderByCreatedAtAsc(semesterId);
        return list.stream().map(WorkflowService::eventView).toList();
    }

    public SafetyEventView acknowledge(UUID eventId, String by) {
        SafetyEvent e = events.findById(eventId).orElseThrow(() -> ApiException.notFound("safety event", eventId));
        e.acknowledge(by.trim());
        return eventView(e);
    }

    // ------------------------------------------------------------------ payload helpers (mirror the harness)
    private List<Map<String, Object>> runForecast(MealPeriod meal) {
        Semester semester = meal.getSemester();
        int baselineCount = (int) meals.countBySemesterIdAndPhase(semester.getId(), Phase.BASELINE);
        int t = meal.getMealIndex();
        int fitPoint = baselineCount + FORECAST_REFIT_EVERY * ((t - baselineCount) / FORECAST_REFIT_EVERY);

        List<Map<String, Object>> history = new ArrayList<>();
        for (MealPeriod m : meals.findBySemesterIdAndMealIndexLessThanOrderByMealIndexAsc(semester.getId(), fitPoint)) {
            Map<String, Object> h = new LinkedHashMap<>();
            h.put("meal", Payloads.meal(m));
            h.put("menu_items", Payloads.menuItems(m));
            h.put("deployed_ordering", deployments.findByMealIdAndSupersededFalse(m.getId()).orElseThrow()
                    .getCandidate().getOrdering());
            h.put("observation", Payloads.observation(observations.findFirstByMealIdOrderByRevisionDesc(m.getId()).orElseThrow()));
            history.add(h);
        }
        Map<String, Object> req = new LinkedHashMap<>();
        req.put("model", "RANDOM_FOREST");
        req.put("history", history);
        req.put("target_meal", Payloads.meal(meal));
        req.put("target_menu_items", Payloads.menuItems(meal));
        req.put("random_seed", semester.getSimSeed() == null ? 0 : semester.getSimSeed());
        Map<String, Object> resp = ml.forecast(req);

        Map<UUID, MenuItem> menu = new HashMap<>();
        meal.getMenuItems().forEach(i -> menu.put(i.getId(), i));
        List<Map<String, Object>> predictions = new ArrayList<>();
        for (Object o : (List<?>) resp.get("predictions")) {
            Map<?, ?> p = (Map<?, ?>) o;
            UUID itemId = UUID.fromString(String.valueOf(p.get("menu_item_id")));
            double value = Payloads.dbl(p.get("predicted_per_100"));
            if (menu.containsKey(itemId)) {
                forecasts.save(new ForecastRecord(meal, menu.get(itemId), value, String.valueOf(resp.get("model_version"))));
            }
            Map<String, Object> f = new LinkedHashMap<>();
            f.put("menu_item_id", itemId.toString());
            f.put("predicted_per_100", value);
            predictions.add(f);
        }
        return predictions;
    }

    private List<Map<String, Object>> learnerLog(MealPeriod meal) {
        List<Map<String, Object>> log = new ArrayList<>();
        for (MealMetrics row : metrics.learnerRows(meal.getSemester().getId(), meal.getMealIndex())) {
            CandidateLayout c = deployments.findByMealIdAndSupersededFalse(row.getMeal().getId()).orElseThrow().getCandidate();
            Map<String, Object> entry = new LinkedHashMap<>();
            entry.put("meal_id", row.getMeal().getId().toString());
            entry.put("phi", c.getPhi());
            entry.put("reward", row.getReward());
            entry.put("deployed_labels", c.getGeneratingLabels());
            log.add(entry);
        }
        return log;
    }

    private List<Double> exposureHistory(MealPeriod meal, int window) {
        List<Double> ds = new ArrayList<>();
        for (Deployment d : deployments.findEarlier(meal.getSemester().getId(), meal.getMealIndex(), PageRequest.of(0, window))) {
            ds.add(d.getCandidate().getD());
        }
        Collections.reverse(ds);   // oldest first, most recent last
        return ds;
    }

    private List<Map<String, Object>> activeCooldowns(Semester semester) {
        List<Map<String, Object>> out = new ArrayList<>();
        for (Cooldown c : cooldowns.findBySemesterIdAndRemainingOccurrencesGreaterThan(semester.getId(), 0)) {
            Map<String, Object> m = new LinkedHashMap<>();
            m.put("policy_label", c.getPolicyLabel());
            m.put("meal_type", c.getMealType().name());
            out.add(m);
        }
        return out;
    }

    private List<Map<String, Object>> sameTypeHistory(MealPeriod meal, int histLen) {
        List<MealMetrics> rows = new ArrayList<>(metrics.sameTypeHistory(meal.getSemester().getId(), meal.getMealType(),
                meal.getMealIndex(), PageRequest.of(0, histLen)));
        Collections.reverse(rows);   // oldest first
        List<Map<String, Object>> out = new ArrayList<>();
        for (MealMetrics r : rows) {
            Map<String, Object> h = new LinkedHashMap<>();
            h.put("meal_id", r.getMeal().getId().toString());
            h.put("log_waste", r.getLogWaste());
            h.put("eligible_uptake", r.getEligibleUptake());
            h.put("uptake_ref", r.getUptakeRef());
            h.put("deployed_labels", deployments.findByMealIdAndSupersededFalse(r.getMeal().getId()).orElseThrow()
                    .getCandidate().getGeneratingLabels());
            out.add(h);
        }
        return out;
    }

    private Optional<MealPeriod> nextSameType(MealPeriod meal) {
        return meals.findFirstBySemesterIdAndMealTypeAndMealIndexGreaterThanOrderByMealIndexAsc(
                meal.getSemester().getId(), meal.getMealType(), meal.getMealIndex());
    }

    private boolean isLastBaselineMeal(MealPeriod meal) {
        return meals.findBySemesterIdAndMealIndex(meal.getSemester().getId(), meal.getMealIndex() + 1)
                .map(n -> n.getPhase() != Phase.BASELINE).orElse(true);
    }

    // ------------------------------------------------------------------ views
    private RecommendationView recommendationView(MealPeriod meal) {
        Recommendation rec = recommendations.findByMealIdAndSupersededFalse(meal.getId()).orElseThrow();
        Map<String, String> names = new HashMap<>();
        meal.getMenuItems().forEach(i -> names.put(i.getId().toString(), i.getDish().getName()));
        List<CandidateView> views = candidates.findByMealIdAndSupersededFalse(meal.getId()).stream()
                .map(c -> new CandidateView(c.getId(), c.getOrdering().stream().map(id -> names.getOrDefault(id, id)).toList(),
                        c.getGeneratingLabels(), c.getD(), c.getM(), c.getPredMean(), c.getBonus(), c.getUcbScore(),
                        c.isExcludedByCooldown(), c.getId().equals(rec.getCandidate().getId())))
                .toList();
        return new RecommendationView(meal.getId(), meal.getMealIndex(), meal.getState(), rec.getSource(),
                rec.getReasonCode(), rec.getCandidate().getId(), rec.getLearnerLogLength(), views);
    }

    private static SafetyEventView eventView(SafetyEvent e) {
        return new SafetyEventView(e.getId(), e.getMeal().getMealIndex(), e.getRule(), e.getObservedValue(),
                e.getThreshold(), e.getAction(), e.getCooldownLabels(), e.getAcknowledgedBy());
    }

    private static EvaluationView evaluationView(MealPeriod meal, Deployment dep, MealMetrics mm, List<SafetyEvent> saved,
                                                 boolean fitted) {
        return new EvaluationView(meal.getId(), meal.getMealIndex(), meal.getState(), meal.getEvalStatus(),
                dep.getCandidate().getGeneratingLabels(), mm.getReward(), mm.getCarbonPerAttendee(),
                mm.getWasteGPerAttendee(), mm.getEligibleUptake(), mm.isLearnerUpdate(),
                saved.stream().map(WorkflowService::eventView).toList(), fitted);
    }
}
'@

W "$main\workflow\CorrectionService.java" @'
package com.sustainabledining.workflow;

import com.sustainabledining.common.ApiException;
import com.sustainabledining.config.ConfigView;
import com.sustainabledining.meal.*;
import com.sustainabledining.semester.Semester;
import com.sustainabledining.workflow.WorkflowDtos.*;
import java.util.*;
import org.springframework.stereotype.Service;
import org.springframework.transaction.annotation.Transactional;

/**
 * Corrects the observation of an already EVALUATED meal and replays the evaluation of that meal and every later
 * evaluated meal, in order. Past layout decisions are NOT re-made (those meals were really served that way); what
 * changes is how they are scored: metrics, rewards, safety events, cooldowns and the forced-P0 flag of the next
 * planned meal. Old metrics and events are kept as superseded rows, old observations as earlier revisions.
 */
@Service
@Transactional
public class CorrectionService {
    private static final Set<MealState> IN_PROGRESS = EnumSet.of(MealState.RECOMMENDED, MealState.DEPLOYED,
            MealState.OBSERVED);

    private final MealPeriodRepository meals;
    private final MealService mealService;
    private final WorkflowService workflow;
    private final ObservationRepository observations;
    private final MealMetricsRepository metrics;
    private final SafetyEventRepository events;
    private final CooldownRepository cooldowns;
    private final ReferenceModelRepository references;

    public CorrectionService(MealPeriodRepository meals, MealService mealService, WorkflowService workflow,
                             ObservationRepository observations, MealMetricsRepository metrics,
                             SafetyEventRepository events, CooldownRepository cooldowns,
                             ReferenceModelRepository references) {
        this.meals = meals;
        this.mealService = mealService;
        this.workflow = workflow;
        this.observations = observations;
        this.metrics = metrics;
        this.events = events;
        this.cooldowns = cooldowns;
        this.references = references;
    }

    public CorrectionView correct(UUID mealId, CorrectionRequest request) {
        MealPeriod meal = mealService.load(mealId);
        if (meal.getState() != MealState.EVALUATED) {
            throw ApiException.conflict("NOT_CORRECTABLE", "meal " + meal.getMealIndex() + " is " + meal.getState()
                    + "; only EVALUATED meals can be corrected");
        }
        Semester semester = meal.getSemester();
        List<MealPeriod> all = meals.findBySemesterIdOrderByMealIndexAsc(semester.getId());
        for (MealPeriod m : all) {
            if (IN_PROGRESS.contains(m.getState())) {
                throw ApiException.conflict("MEAL_IN_PROGRESS", "meal " + m.getMealIndex() + " is " + m.getState()
                        + "; finish it before correcting earlier data, so its recommendation and evaluation agree");
            }
        }
        boolean referenceFitted = references.findBySemesterId(semester.getId()).isPresent();
        if (meal.getPhase() == Phase.BASELINE && referenceFitted) {
            throw ApiException.conflict("REFERENCE_FROZEN", "baseline meal " + meal.getMealIndex()
                    + " cannot be corrected after the reference model was fitted: the reference is frozen so that "
                    + "every reward in the semester is measured against the same baseline");
        }

        int revision = observations.findFirstByMealIdOrderByRevisionDesc(mealId)
                .map(o -> o.getRevision() + 1).orElse(1);
        ObservationRequest corrected = new ObservationRequest(request.actualAttendance(), request.aggregateWasteG(),
                request.items(), request.enteredBy());
        String reason = request.reason().trim();
        observations.saveAndFlush(workflow.buildObservation(meal, revision, corrected, "MANUAL", reason));

        // Replay this meal and every later evaluated meal, oldest first (safety rules read earlier same-type meals).
        List<ReplayChange> changes = new ArrayList<>();
        int replayed = 0;
        for (MealPeriod m : all) {
            if (m.getMealIndex() < meal.getMealIndex() || m.getState() != MealState.EVALUATED) {
                continue;
            }
            Optional<MealMetrics> old = metrics.findByMealIdAndSupersededFalse(m.getId());
            List<SafetyEvent> oldEvents = events.findByMealIdAndSupersededFalse(m.getId());
            Double rewardBefore = old.map(MealMetrics::getReward).orElse(null);
            List<String> rulesBefore = rules(oldEvents);
            old.ifPresent(MealMetrics::supersede);
            oldEvents.forEach(SafetyEvent::supersede);
            metrics.flush();   // the partial unique index allows one active metrics row per meal

            WorkflowService.Evaluated ev = workflow.computeEvaluation(m);
            replayed++;
            Double rewardAfter = ev.metrics().getReward();
            List<String> rulesAfter = rules(ev.events());
            if (m.getId().equals(mealId) || !Objects.equals(rewardBefore, rewardAfter) || !rulesBefore.equals(rulesAfter)) {
                changes.add(new ReplayChange(m.getMealIndex(), m.getMealType(), rewardBefore, rewardAfter,
                        rulesBefore, rulesAfter));
            }
        }

        List<Integer> forced = rebuildSafetyState(semester, all);
        if (!referenceFitted && baselineComplete(all)) {
            referenceFitted = workflow.tryFitReference(semester);
        }
        List<CooldownView> active = cooldowns.findBySemesterIdAndRemainingOccurrencesGreaterThan(semester.getId(), 0)
                .stream().map(c -> new CooldownView(c.getPolicyLabel(), c.getMealType(), c.getRemainingOccurrences()))
                .toList();
        return new CorrectionView(mealId, meal.getMealIndex(), revision, reason, replayed, changes, active, forced,
                referenceFitted);
    }

    @Transactional(readOnly = true)
    public List<ObservationView> history(UUID mealId) {
        mealService.load(mealId);
        List<Observation> list = observations.findByMealIdOrderByRevisionAsc(mealId);
        List<ObservationView> out = new ArrayList<>();
        for (int i = 0; i < list.size(); i++) {
            Observation o = list.get(i);
            out.add(new ObservationView(o.getId(), o.getRevision(), o.getActualAttendance(), o.getAggregateWasteG(),
                    o.getSource(), o.getEnteredBy(), o.getCorrectionReason(), o.getCreatedAt(), i == list.size() - 1));
        }
        return out;
    }

    /**
     * Recomputes cooldowns from scratch by walking every evaluated meal with its (current) safety events, using
     * the same rules as WorkflowService.evaluate: a non-excluded meal first counts down the cooldowns of its meal
     * type, then its events start new ones. Then sets forced P0 on the next planned meal of each type.
     * Returns the indices of the planned meals that are now forced to P0.
     */
    private List<Integer> rebuildSafetyState(Semester semester, List<MealPeriod> all) {
        int occurrences = new ConfigView(semester.getConfig().getBody()).getInt("safety.cooldown_occurrences");
        cooldowns.deleteAll(cooldowns.findBySemesterId(semester.getId()));
        cooldowns.flush();   // deletes must reach the database before inserts with the same unique key

        Map<String, Cooldown> state = new LinkedHashMap<>();
        Map<MealType, MealPeriod> lastEvaluated = new EnumMap<>(MealType.class);
        for (MealPeriod m : all) {
            if (m.getState() != MealState.EVALUATED) {
                continue;
            }
            lastEvaluated.put(m.getMealType(), m);
            if (m.getEvalStatus() == EvalStatus.EXCLUDED_ZERO_ATTENDANCE) {
                continue;
            }
            for (Cooldown c : state.values()) {
                if (c.getMealType() == m.getMealType()) {
                    c.decrement();
                }
            }
            for (SafetyEvent e : events.findByMealIdAndSupersededFalse(m.getId())) {
                for (String label : e.getCooldownLabels()) {
                    Cooldown c = state.computeIfAbsent(label + "|" + m.getMealType(),
                            k -> new Cooldown(semester, label, m.getMealType()));
                    c.reset(occurrences, e);
                }
            }
        }
        cooldowns.saveAll(state.values());

        for (MealPeriod m : all) {
            if (m.getState() == MealState.PLANNED) {
                m.setForceP0(false);
            }
        }
        List<Integer> forced = new ArrayList<>();
        for (MealPeriod last : lastEvaluated.values()) {
            boolean force = last.getEvalStatus() == EvalStatus.EXCLUDED_ZERO_ATTENDANCE
                    ? last.isForceP0()   // a skipped meal passes its rollback on
                    : events.findByMealIdAndSupersededFalse(last.getId()).stream()
                            .anyMatch(e -> "ROLLBACK".equals(e.getAction()));
            if (!force) {
                continue;
            }
            for (MealPeriod m : all) {
                if (m.getMealIndex() > last.getMealIndex() && m.getMealType() == last.getMealType()) {
                    if (m.getState() == MealState.PLANNED) {
                        m.setForceP0(true);
                        forced.add(m.getMealIndex());
                    }
                    break;
                }
            }
        }
        Collections.sort(forced);
        return forced;
    }

    private static boolean baselineComplete(List<MealPeriod> all) {
        return all.stream().filter(m -> m.getPhase() == Phase.BASELINE)
                .allMatch(m -> m.getState() == MealState.EVALUATED);
    }

    private static List<String> rules(List<SafetyEvent> list) {
        return list.stream().map(SafetyEvent::getRule).sorted().toList();
    }
}
'@

W "$main\workflow\CorrectionController.java" @'
package com.sustainabledining.workflow;

import com.sustainabledining.workflow.WorkflowDtos.*;
import jakarta.validation.Valid;
import java.util.List;
import java.util.UUID;
import org.springframework.web.bind.annotation.*;

@RestController
public class CorrectionController {
    private final CorrectionService corrections;

    public CorrectionController(CorrectionService corrections) {
        this.corrections = corrections;
    }

    /** Replaces the observation of an EVALUATED meal (new revision) and re-evaluates it and all later meals. */
    @PostMapping("/api/meals/{id}/observation/correction")
    public CorrectionView correct(@PathVariable UUID id, @Valid @RequestBody CorrectionRequest request) {
        return corrections.correct(id, request);
    }

    /** Every revision of the meal's observation, oldest first; the last one is the one in use. */
    @GetMapping("/api/meals/{id}/observations")
    public List<ObservationView> observations(@PathVariable UUID id) {
        return corrections.history(id);
    }
}
'@

W "$main\imports\CsvTable.java" @'
package com.sustainabledining.imports;

import com.sustainabledining.common.ApiError;
import com.sustainabledining.common.ApiException;
import java.util.*;
import org.springframework.http.HttpStatus;

/**
 * A small RFC 4180 CSV reader: comma separated, optional double quotes ("" inside quotes is a literal quote),
 * CRLF or LF line endings, UTF-8 BOM ignored, blank lines skipped. Header names are trimmed and lower-cased.
 * Line numbers refer to the physical line where each record starts, so error messages match a text editor.
 */
final class CsvTable {

    record Row(int line, Map<String, String> values) {
        /** The trimmed cell value, or "" when the column is missing or empty. */
        String get(String column) {
            String v = values.get(column);
            return v == null ? "" : v.trim();
        }
    }

    final List<String> header;
    final List<Row> rows;

    private CsvTable(List<String> header, List<Row> rows) {
        this.header = header;
        this.rows = rows;
    }

    static CsvTable parse(String text, int maxRows) {
        String s = text == null ? "" : text;
        if (s.startsWith("﻿")) {
            s = s.substring(1);
        }
        List<List<String>> records = new ArrayList<>();
        List<Integer> startLines = new ArrayList<>();
        List<String> fields = new ArrayList<>();
        StringBuilder field = new StringBuilder();
        boolean inQuotes = false;
        boolean fieldWasQuoted = false;
        int line = 1;
        int recordStart = 1;

        for (int i = 0; i < s.length(); i++) {
            char c = s.charAt(i);
            if (inQuotes) {
                if (c == '"') {
                    if (i + 1 < s.length() && s.charAt(i + 1) == '"') {
                        field.append('"');
                        i++;
                    } else {
                        inQuotes = false;
                    }
                } else {
                    if (c == '\n') line++;
                    field.append(c);
                }
            } else if (c == '"' && field.length() == 0 && !fieldWasQuoted) {
                inQuotes = true;
                fieldWasQuoted = true;
            } else if (c == ',') {
                fields.add(field.toString());
                field.setLength(0);
                fieldWasQuoted = false;
            } else if (c == '\r' || c == '\n') {
                if (c == '\r' && i + 1 < s.length() && s.charAt(i + 1) == '\n') {
                    i++;
                }
                fields.add(field.toString());
                field.setLength(0);
                fieldWasQuoted = false;
                addRecord(records, startLines, fields, recordStart);
                fields = new ArrayList<>();
                line++;
                recordStart = line;
            } else {
                field.append(c);
            }
        }
        if (inQuotes) {
            throw malformed("line " + recordStart, "a quoted value is never closed");
        }
        if (field.length() > 0 || !fields.isEmpty() || fieldWasQuoted) {
            fields.add(field.toString());
            addRecord(records, startLines, fields, recordStart);
        }
        if (records.isEmpty()) {
            throw malformed("file", "the file is empty; the first line must be the header");
        }

        List<String> header = new ArrayList<>();
        for (String h : records.get(0)) {
            String name = h.trim().toLowerCase(Locale.ROOT);
            if (name.isEmpty()) {
                throw malformed("line " + startLines.get(0), "the header has an empty column name");
            }
            if (header.contains(name)) {
                throw malformed("line " + startLines.get(0), "column '" + name + "' appears twice in the header");
            }
            header.add(name);
        }
        if (records.size() - 1 > maxRows) {
            throw malformed("file", "too many rows (" + (records.size() - 1) + "); the limit is " + maxRows);
        }
        List<Row> rows = new ArrayList<>();
        for (int r = 1; r < records.size(); r++) {
            List<String> rec = records.get(r);
            if (rec.size() > header.size()) {
                throw malformed("line " + startLines.get(r), "has " + rec.size() + " values but the header has "
                        + header.size() + " columns (is there an unquoted comma?)");
            }
            Map<String, String> values = new LinkedHashMap<>();
            for (int k = 0; k < header.size(); k++) {
                values.put(header.get(k), k < rec.size() ? rec.get(k) : "");
            }
            rows.add(new Row(startLines.get(r), values));
        }
        return new CsvTable(header, rows);
    }

    /** Throws one error listing every required column that the header lacks. */
    void requireColumns(String... required) {
        List<ApiError.Detail> missing = new ArrayList<>();
        for (String col : required) {
            if (!header.contains(col)) {
                missing.add(new ApiError.Detail("header", "missing column '" + col + "'"));
            }
        }
        if (!missing.isEmpty()) {
            throw new ApiException(HttpStatus.UNPROCESSABLE_ENTITY, "IMPORT_INVALID",
                    "the CSV header must contain: " + String.join(", ", required), missing);
        }
    }

    private static void addRecord(List<List<String>> records, List<Integer> startLines, List<String> fields, int start) {
        boolean blank = fields.stream().allMatch(f -> f.trim().isEmpty());
        if (!blank) {
            records.add(fields);
            startLines.add(start);
        }
    }

    private static ApiException malformed(String where, String message) {
        return new ApiException(HttpStatus.UNPROCESSABLE_ENTITY, "CSV_MALFORMED", "the file is not valid CSV",
                List.of(new ApiError.Detail(where, message)));
    }
}
'@

W "$main\imports\ImportDtos.java" @'
package com.sustainabledining.imports;

import com.sustainabledining.meal.MealState;
import com.sustainabledining.meal.MealType;
import java.time.LocalDate;
import java.util.List;

public final class ImportDtos {
    private ImportDtos() {}

    /** What the import did (or, in a dry run, would do) to one meal. */
    public record ImportedMeal(int mealIndex, LocalDate date, MealType mealType, String action, MealState state,
                               Double reward, int safetyEvents) {}

    public record ImportResult(String kind, boolean dryRun, int rowsRead, int mealsAffected, List<ImportedMeal> meals) {}
}
'@

W "$main\imports\ImportService.java" @'
package com.sustainabledining.imports;

import com.sustainabledining.catalog.Dish;
import com.sustainabledining.catalog.DishRepository;
import com.sustainabledining.common.ApiError;
import com.sustainabledining.common.ApiException;
import com.sustainabledining.imports.CsvTable.Row;
import com.sustainabledining.imports.ImportDtos.ImportResult;
import com.sustainabledining.imports.ImportDtos.ImportedMeal;
import com.sustainabledining.meal.*;
import com.sustainabledining.meal.MealDtos.PlanItem;
import com.sustainabledining.meal.MealDtos.PlanRequest;
import com.sustainabledining.semester.Semester;
import com.sustainabledining.semester.SemesterMode;
import com.sustainabledining.semester.SemesterService;
import com.sustainabledining.workflow.WorkflowDtos.DeployRequest;
import com.sustainabledining.workflow.WorkflowDtos.EvaluationView;
import com.sustainabledining.workflow.WorkflowDtos.ObservationRequest;
import com.sustainabledining.workflow.WorkflowDtos.ObservedItem;
import com.sustainabledining.workflow.WorkflowService;
import java.math.BigDecimal;
import java.time.LocalDate;
import java.time.format.DateTimeParseException;
import java.util.*;
import org.springframework.http.HttpStatus;
import org.springframework.stereotype.Service;
import org.springframework.transaction.annotation.Transactional;

/**
 * Bulk entry for LIVE semesters from CSV files. One row per (meal, dish). A file is all-or-nothing: it is fully
 * checked first, and if anything fails while applying it, the whole transaction is rolled back.
 *
 * Menus:        date, meal_type, dish, slot, expected_attendance [, role]
 * Observations: date, meal_type, dish, portions_taken, attendance, total_waste_g [, waste_g]
 *
 * Observation imports run each meal through the normal workflow (observe, then evaluate). Baseline meals that are
 * still PLANNED are recommended and deployed first, because during the baseline the layout is always the neutral
 * one; any later meal must already be DEPLOYED, since only the manager knows which layout was really served.
 */
@Service
@Transactional
public class ImportService {
    static final int MAX_ROWS = 20_000;

    private final SemesterService semesters;
    private final MealPeriodRepository meals;
    private final MealService mealService;
    private final DishRepository dishes;
    private final WorkflowService workflow;

    public ImportService(SemesterService semesters, MealPeriodRepository meals, MealService mealService,
                         DishRepository dishes, WorkflowService workflow) {
        this.semesters = semesters;
        this.meals = meals;
        this.mealService = mealService;
        this.dishes = dishes;
        this.workflow = workflow;
    }

    // ------------------------------------------------------------------ menus
    private static final class MenuDraft {
        final MealPeriod meal;
        final int expected;
        final int firstLine;
        final List<PlanItem> items = new ArrayList<>();

        MenuDraft(MealPeriod meal, int expected, int firstLine) {
            this.meal = meal;
            this.expected = expected;
            this.firstLine = firstLine;
        }
    }

    public ImportResult importMenus(UUID semesterId, String csv, boolean dryRun) {
        Semester semester = liveSemester(semesterId);
        CsvTable table = CsvTable.parse(csv, MAX_ROWS);
        table.requireColumns("date", "meal_type", "dish", "slot", "expected_attendance");
        Map<String, MealPeriod> mealByKey = mealIndex(semester);
        Map<String, Dish> dishByName = dishIndex();
        List<ApiError.Detail> errors = new ArrayList<>();
        Map<Integer, MenuDraft> drafts = new TreeMap<>();

        for (Row row : table.rows) {
            String where = "line " + row.line();
            MealPeriod meal = resolveMeal(row, mealByKey, errors);
            Dish dish = resolveDish(row, dishByName, errors);
            Integer slot = parseInt(row, "slot", 1, errors);
            Integer expected = parseInt(row, "expected_attendance", 0, errors);
            ItemRole role = parseRole(row, dish, errors);
            if (meal == null || dish == null || slot == null || expected == null || role == null) {
                continue;
            }
            if (meal.getState() != MealState.PLANNED) {
                errors.add(new ApiError.Detail(where, label(meal) + " is " + meal.getState()
                        + "; menus can only be imported for PLANNED meals"));
                continue;
            }
            MenuDraft draft = drafts.computeIfAbsent(meal.getMealIndex(), k -> new MenuDraft(meal, expected, row.line()));
            if (draft.expected != expected) {
                errors.add(new ApiError.Detail(where + ": expected_attendance", "is " + expected + " but line "
                        + draft.firstLine + " gives " + draft.expected + " for the same meal"));
            }
            draft.items.add(new PlanItem(dish.getId(), role, slot));
        }
        if (table.rows.isEmpty()) {
            errors.add(new ApiError.Detail("file", "no data rows after the header"));
        }
        throwIfAny(errors);

        List<ImportedMeal> out = new ArrayList<>();
        for (MenuDraft d : drafts.values()) {
            if (!dryRun) {
                try {
                    mealService.plan(d.meal.getId(), new PlanRequest(d.expected, d.items));
                } catch (ApiException e) {
                    errors.add(new ApiError.Detail(label(d.meal), e.getMessage()));
                    for (ApiError.Detail detail : e.details()) {
                        errors.add(new ApiError.Detail(label(d.meal) + ": " + detail.field(), detail.message()));
                    }
                    continue;
                }
            }
            out.add(new ImportedMeal(d.meal.getMealIndex(), d.meal.getMealDate(), d.meal.getMealType(),
                    dryRun ? "WOULD_PLAN" : "PLANNED", d.meal.getState(), null, 0));
        }
        throwIfAny(errors);
        return new ImportResult("MENUS", dryRun, table.rows.size(), out.size(), out);
    }

    // ------------------------------------------------------------------ observations
    private static final class ObservationDraft {
        final MealPeriod meal;
        final int attendance;
        final BigDecimal totalWaste;
        final int firstLine;
        final Map<String, ObservedRow> byDish = new LinkedHashMap<>();

        ObservationDraft(MealPeriod meal, int attendance, BigDecimal totalWaste, int firstLine) {
            this.meal = meal;
            this.attendance = attendance;
            this.totalWaste = totalWaste;
            this.firstLine = firstLine;
        }
    }

    private record ObservedRow(int line, String dishName, int portions, BigDecimal wasteG) {}

    public ImportResult importObservations(UUID semesterId, String csv, String enteredBy, boolean dryRun) {
        Semester semester = liveSemester(semesterId);
        String by = enteredBy == null || enteredBy.isBlank() ? "csv-import" : enteredBy.trim();
        CsvTable table = CsvTable.parse(csv, MAX_ROWS);
        table.requireColumns("date", "meal_type", "dish", "portions_taken", "attendance", "total_waste_g");
        Map<String, MealPeriod> mealByKey = mealIndex(semester);
        List<ApiError.Detail> errors = new ArrayList<>();
        Map<Integer, ObservationDraft> drafts = new TreeMap<>();

        for (Row row : table.rows) {
            String where = "line " + row.line();
            MealPeriod meal = resolveMeal(row, mealByKey, errors);
            String dishName = row.get("dish");
            if (dishName.isEmpty()) {
                errors.add(new ApiError.Detail(where + ": dish", "is empty"));
            }
            Integer portions = parseInt(row, "portions_taken", 0, errors);
            Integer attendance = parseInt(row, "attendance", 0, errors);
            BigDecimal totalWaste = parseDecimal(row, "total_waste_g", true, errors);
            BigDecimal wasteG = parseDecimal(row, "waste_g", false, errors);
            if (meal == null || dishName.isEmpty() || portions == null || attendance == null || totalWaste == null
                    || (wasteG == null && !row.get("waste_g").isEmpty())) {
                continue;
            }
            ObservationDraft draft = drafts.computeIfAbsent(meal.getMealIndex(),
                    k -> new ObservationDraft(meal, attendance, totalWaste, row.line()));
            if (draft.attendance != attendance) {
                errors.add(new ApiError.Detail(where + ": attendance", "is " + attendance + " but line "
                        + draft.firstLine + " gives " + draft.attendance + " for the same meal"));
            }
            if (draft.totalWaste.compareTo(totalWaste) != 0) {
                errors.add(new ApiError.Detail(where + ": total_waste_g", "is " + totalWaste.toPlainString()
                        + " but line " + draft.firstLine + " gives " + draft.totalWaste.toPlainString()
                        + " for the same meal"));
            }
            String key = dishName.toLowerCase(Locale.ROOT);
            if (draft.byDish.containsKey(key)) {
                errors.add(new ApiError.Detail(where + ": dish", "'" + dishName + "' is listed twice for "
                        + label(meal) + " (first on line " + draft.byDish.get(key).line() + ")"));
                continue;
            }
            draft.byDish.put(key, new ObservedRow(row.line(), dishName, portions, wasteG));
        }
        if (table.rows.isEmpty()) {
            errors.add(new ApiError.Detail("file", "no data rows after the header"));
        }

        // Checks that need the meal itself: its state and its menu.
        for (ObservationDraft d : drafts.values()) {
            MealPeriod meal = d.meal;
            String where = "line " + d.firstLine + " (" + label(meal) + ")";
            if (meal.getMenuItems().isEmpty()) {
                errors.add(new ApiError.Detail(where, "has no menu yet; import or plan the menu first"));
                continue;
            }
            MealState state = meal.getState();
            boolean autoAdvance = state == MealState.PLANNED && meal.getPhase() == Phase.BASELINE;
            if (state == MealState.EVALUATED) {
                errors.add(new ApiError.Detail(where, "already has an observation; to change it use "
                        + "POST /api/meals/" + meal.getId() + "/observation/correction"));
                continue;
            }
            if (state != MealState.DEPLOYED && !autoAdvance) {
                errors.add(new ApiError.Detail(where, "is " + state + "; outside the baseline a meal must be "
                        + "recommended and deployed before its observation can be imported"));
                continue;
            }
            Set<String> onMenu = new HashSet<>();
            for (MenuItem item : meal.getMenuItems()) {
                String name = item.getDish().getName().toLowerCase(Locale.ROOT);
                onMenu.add(name);
                if (!d.byDish.containsKey(name)) {
                    errors.add(new ApiError.Detail(where, "no row for '" + item.getDish().getName()
                            + "', which is on the menu (every menu dish needs a row, use 0 if none was taken)"));
                }
            }
            for (ObservedRow r : d.byDish.values()) {
                if (!onMenu.contains(r.dishName().toLowerCase(Locale.ROOT))) {
                    errors.add(new ApiError.Detail("line " + r.line(), "'" + r.dishName() + "' is not on the menu of "
                            + label(meal)));
                }
            }
        }
        throwIfAny(errors);

        List<ImportedMeal> out = new ArrayList<>();
        for (ObservationDraft d : drafts.values()) {
            MealPeriod meal = d.meal;
            boolean advanced = meal.getState() == MealState.PLANNED;
            if (dryRun) {
                out.add(new ImportedMeal(meal.getMealIndex(), meal.getMealDate(), meal.getMealType(),
                        advanced ? "WOULD_DEPLOY_NEUTRAL_AND_OBSERVE" : "WOULD_OBSERVE", meal.getState(), null, 0));
                continue;
            }
            try {
                if (advanced) {
                    workflow.recommend(meal.getId());
                    workflow.deploy(meal.getId(), new DeployRequest(null, by, null));
                }
                List<ObservedItem> items = new ArrayList<>();
                for (MenuItem item : meal.getMenuItems()) {
                    ObservedRow r = d.byDish.get(item.getDish().getName().toLowerCase(Locale.ROOT));
                    items.add(new ObservedItem(item.getId(), r.portions(), r.wasteG()));
                }
                workflow.observe(meal.getId(), new ObservationRequest(d.attendance, d.totalWaste, items, by), "CSV");
                EvaluationView v = workflow.evaluate(meal.getId());
                out.add(new ImportedMeal(meal.getMealIndex(), meal.getMealDate(), meal.getMealType(),
                        advanced ? "DEPLOYED_NEUTRAL_AND_OBSERVED" : "OBSERVED", v.state(), v.reward(),
                        v.safetyEvents().size()));
            } catch (ApiException e) {
                throw new ApiException(e.status(), e.code(), label(meal) + ": " + e.getMessage()
                        + " (nothing from this file was saved)", e.details());
            }
        }
        return new ImportResult("OBSERVATIONS", dryRun, table.rows.size(), out.size(), out);
    }

    // ------------------------------------------------------------------ helpers
    private Semester liveSemester(UUID semesterId) {
        Semester semester = semesters.load(semesterId);
        if (semester.getMode() != SemesterMode.LIVE) {
            throw ApiException.conflict("NOT_LIVE",
                    "CSV imports are for LIVE semesters; demo semesters get their data from the simulator");
        }
        return semester;
    }

    private Map<String, MealPeriod> mealIndex(Semester semester) {
        Map<String, MealPeriod> out = new HashMap<>();
        for (MealPeriod m : meals.findBySemesterIdOrderByMealIndexAsc(semester.getId())) {
            out.put(m.getMealDate() + "|" + m.getMealType(), m);
        }
        return out;
    }

    private Map<String, Dish> dishIndex() {
        Map<String, Dish> out = new HashMap<>();
        for (Dish d : dishes.findAll()) {
            out.put(d.getName().toLowerCase(Locale.ROOT), d);
        }
        return out;
    }

    private static MealPeriod resolveMeal(Row row, Map<String, MealPeriod> mealByKey, List<ApiError.Detail> errors) {
        String where = "line " + row.line();
        LocalDate date;
        MealType type;
        try {
            date = LocalDate.parse(row.get("date"));
        } catch (DateTimeParseException e) {
            errors.add(new ApiError.Detail(where + ": date", "'" + row.get("date") + "' is not a date like 2026-07-06"));
            return null;
        }
        try {
            type = MealType.valueOf(row.get("meal_type").toUpperCase(Locale.ROOT));
        } catch (IllegalArgumentException e) {
            errors.add(new ApiError.Detail(where + ": meal_type", "'" + row.get("meal_type")
                    + "' must be BREAKFAST, LUNCH or DINNER"));
            return null;
        }
        MealPeriod meal = mealByKey.get(date + "|" + type);
        if (meal == null) {
            errors.add(new ApiError.Detail(where, "this semester has no meal on " + date + " " + type));
        }
        return meal;
    }

    private static Dish resolveDish(Row row, Map<String, Dish> dishByName, List<ApiError.Detail> errors) {
        String name = row.get("dish");
        Dish dish = dishByName.get(name.toLowerCase(Locale.ROOT));
        if (dish == null) {
            errors.add(new ApiError.Detail("line " + row.line() + ": dish", name.isEmpty() ? "is empty"
                    : "unknown dish '" + name + "' (add it to the dish catalogue first)"));
        }
        return dish;
    }

    private static ItemRole parseRole(Row row, Dish dish, List<ApiError.Detail> errors) {
        String raw = row.get("role");
        if (raw.isEmpty()) {
            return dish == null ? null : dish.isEligibleByDefault() ? ItemRole.ELIGIBLE : ItemRole.FIXED;
        }
        try {
            return ItemRole.valueOf(raw.toUpperCase(Locale.ROOT));
        } catch (IllegalArgumentException e) {
            errors.add(new ApiError.Detail("line " + row.line() + ": role", "'" + raw + "' must be ELIGIBLE or FIXED"));
            return null;
        }
    }

    private static Integer parseInt(Row row, String column, int min, List<ApiError.Detail> errors) {
        String raw = row.get(column);
        try {
            int v = Integer.parseInt(raw);
            if (v < min) {
                errors.add(new ApiError.Detail("line " + row.line() + ": " + column, "must be at least " + min));
                return null;
            }
            return v;
        } catch (NumberFormatException e) {
            errors.add(new ApiError.Detail("line " + row.line() + ": " + column,
                    raw.isEmpty() ? "is empty" : "'" + raw + "' is not a whole number"));
            return null;
        }
    }

    /** Non-negative decimal. An optional column that is empty gives null without an error. */
    private static BigDecimal parseDecimal(Row row, String column, boolean required, List<ApiError.Detail> errors) {
        String raw = row.get(column);
        if (raw.isEmpty()) {
            if (required) {
                errors.add(new ApiError.Detail("line " + row.line() + ": " + column, "is empty"));
            }
            return null;
        }
        try {
            BigDecimal v = new BigDecimal(raw);
            if (v.signum() < 0) {
                errors.add(new ApiError.Detail("line " + row.line() + ": " + column, "cannot be negative"));
                return null;
            }
            return v;
        } catch (NumberFormatException e) {
            errors.add(new ApiError.Detail("line " + row.line() + ": " + column, "'" + raw + "' is not a number"));
            return null;
        }
    }

    private static String label(MealPeriod m) {
        return m.getMealDate() + " " + m.getMealType() + " (meal " + m.getMealIndex() + ")";
    }

    private static void throwIfAny(List<ApiError.Detail> errors) {
        if (!errors.isEmpty()) {
            List<ApiError.Detail> shown = errors.size() > 200 ? errors.subList(0, 200) : errors;
            throw new ApiException(HttpStatus.UNPROCESSABLE_ENTITY, "IMPORT_INVALID",
                    "the file has " + errors.size() + " problem(s); nothing was saved", new ArrayList<>(shown));
        }
    }
}
'@

W "$main\imports\ImportController.java" @'
package com.sustainabledining.imports;

import com.sustainabledining.common.ApiException;
import com.sustainabledining.imports.ImportDtos.ImportResult;
import java.io.IOException;
import java.nio.charset.StandardCharsets;
import java.util.UUID;
import org.springframework.http.MediaType;
import org.springframework.web.bind.annotation.*;
import org.springframework.web.multipart.MultipartFile;

/**
 * CSV upload, either as the raw request body (Content-Type text/csv) or as a form upload (multipart field "file").
 * Add ?dryRun=true to check a file without saving anything.
 */
@RestController
@RequestMapping("/api/semesters/{id}/import")
public class ImportController {
    private final ImportService imports;

    public ImportController(ImportService imports) {
        this.imports = imports;
    }

    @PostMapping(value = "/menus", consumes = {"text/csv", MediaType.TEXT_PLAIN_VALUE})
    public ImportResult menus(@PathVariable UUID id, @RequestBody(required = false) byte[] csv,
                              @RequestParam(defaultValue = "false") boolean dryRun) {
        return imports.importMenus(id, utf8(csv), dryRun);
    }

    @PostMapping(value = "/menus", consumes = MediaType.MULTIPART_FORM_DATA_VALUE)
    public ImportResult menusFile(@PathVariable UUID id, @RequestParam("file") MultipartFile file,
                                  @RequestParam(defaultValue = "false") boolean dryRun) {
        return imports.importMenus(id, read(file), dryRun);
    }

    @PostMapping(value = "/observations", consumes = {"text/csv", MediaType.TEXT_PLAIN_VALUE})
    public ImportResult observations(@PathVariable UUID id, @RequestBody(required = false) byte[] csv,
                                     @RequestParam(defaultValue = "csv-import") String enteredBy,
                                     @RequestParam(defaultValue = "false") boolean dryRun) {
        return imports.importObservations(id, utf8(csv), enteredBy, dryRun);
    }

    @PostMapping(value = "/observations", consumes = MediaType.MULTIPART_FORM_DATA_VALUE)
    public ImportResult observationsFile(@PathVariable UUID id, @RequestParam("file") MultipartFile file,
                                         @RequestParam(defaultValue = "csv-import") String enteredBy,
                                         @RequestParam(defaultValue = "false") boolean dryRun) {
        return imports.importObservations(id, read(file), enteredBy, dryRun);
    }

    /** Always UTF-8, whatever charset the client declared (Excel and PowerShell often declare none). */
    private static String utf8(byte[] body) {
        return body == null ? "" : new String(body, StandardCharsets.UTF_8);
    }

    private static String read(MultipartFile file) {
        try {
            return new String(file.getBytes(), StandardCharsets.UTF_8);
        } catch (IOException e) {
            throw ApiException.unprocessable("CSV_MALFORMED", "the uploaded file could not be read");
        }
    }
}
'@

W "$test\workflow\FakeMlGateway.java" @'
package com.sustainabledining.workflow;

import com.sustainabledining.integration.MlGateway;
import java.util.*;

/** Stand-in for the Python ML service so the Java workflow can be tested on its own. */
public class FakeMlGateway implements MlGateway {
    public Map<String, Object> lastRecommend;
    public Map<String, Object> lastEvaluate;
    public int fitCalls;
    public int evaluateCalls;
    public List<Map<String, Object>> nextEvents = new ArrayList<>();

    public void reset() {
        lastRecommend = null;
        lastEvaluate = null;
        fitCalls = 0;
        evaluateCalls = 0;
        spikeAbove = null;
        nextEvents = new ArrayList<>();
    }

    @Override
    @SuppressWarnings("unchecked")
    public Map<String, Object> recommend(Map<String, Object> req) {
        lastRecommend = req;
        List<Map<String, Object>> items = (List<Map<String, Object>>) req.get("menu_items");
        List<String> standard = items.stream().filter(i -> "ELIGIBLE".equals(i.get("role")))
                .sorted(Comparator.comparingInt(i -> ((Number) i.get("standard_slot")).intValue()))
                .map(i -> String.valueOf(i.get("id"))).toList();
        List<String> reversed = new ArrayList<>(standard);
        Collections.reverse(reversed);
        String mealType = String.valueOf(((Map<String, Object>) req.get("meal")).get("meal_type"));
        long cooling = ((List<Map<String, Object>>) req.get("active_cooldowns")).stream()
                .filter(c -> mealType.equals(c.get("meal_type"))).count();
        boolean strongBlocked = cooling >= 2;
        Map<String, Object> neutral = candidate(standard, "a".repeat(64), List.of("P0", "P1"), 0.0, false);
        Map<String, Object> strong = candidate(reversed, "b".repeat(64), List.of("P2", "P3"), 0.5, strongBlocked);
        String phase = String.valueOf(req.get("phase"));
        boolean force = Boolean.TRUE.equals(req.get("force_p0"));
        boolean pickNeutral = "BASELINE".equals(phase) || force || strongBlocked;
        Map<String, Object> resp = new HashMap<>();
        resp.put("candidates", List.of(neutral, strong));
        resp.put("chosen_hash", pickNeutral ? "a".repeat(64) : "b".repeat(64));
        resp.put("source", force ? "ROLLBACK" : "BASELINE".equals(phase) ? "BASELINE" : "WARMUP".equals(phase) ? "WARMUP" : "LEARNER");
        resp.put("reason_code", force ? "FORCED_P0_ROLLBACK" : "BASELINE".equals(phase) ? "BASELINE_NEUTRAL" : "HIGHEST_UCB");
        resp.put("learner_log_length", ((List<?>) req.get("learner_log")).size());
        resp.put("feature_schema_version", "v1");
        return resp;
    }

    private static Map<String, Object> candidate(List<String> ordering, String hash, List<String> labels, double d,
                                                 boolean excluded) {
        List<Double> phi = new ArrayList<>(Collections.nCopies(16, 0.0));
        phi.set(0, 1.0);
        phi.set(10, d);
        Map<String, Object> c = new HashMap<>();
        c.put("ordering", ordering);
        c.put("ordering_hash", hash);
        c.put("generating_labels", labels);
        c.put("d", d);
        c.put("m", d);
        c.put("phi", phi);
        c.put("pred_mean", null);
        c.put("bonus", null);
        c.put("ucb_score", null);
        c.put("excluded_by_cooldown", excluded);
        return c;
    }

    /** When set, a meal whose waste per attendee is above this fires a WASTE_SPIKE (like the real safety rule). */
    public Double spikeAbove;

    /**
     * Waste per attendee comes from the observation, so corrections change the outcome. The reward is
     * 0.04 at 30 g per attendee and falls by 1.0 for every extra 30 g.
     */
    @Override
    @SuppressWarnings("unchecked")
    public Map<String, Object> evaluate(Map<String, Object> req) {
        lastEvaluate = req;
        evaluateCalls++;
        boolean hasRef = req.get("reference_model") != null;
        Map<String, Object> obs = (Map<String, Object>) req.get("observation");
        int attendance = ((Number) obs.get("actual_attendance")).intValue();
        double waste = ((Number) obs.get("aggregate_waste_g")).doubleValue();
        Map<String, Object> resp = new HashMap<>();
        Map<String, Object> m = new HashMap<>();
        if (attendance == 0) {
            for (String k : List.of("carbon_per_attendee", "waste_g_per_attendee", "log_waste", "eligible_uptake",
                    "total_portions_per_attendee", "c_ref", "w_ref", "uptake_ref", "z_c", "z_w", "reward_unclipped",
                    "reward")) {
                m.put(k, null);
            }
            nextEvents = new ArrayList<>();
            resp.put("eval_status", "EXCLUDED_ZERO_ATTENDANCE");
            resp.put("metrics", m);
            resp.put("safety_events", List.of());
            resp.put("force_p0_next", false);
            resp.put("learner_update", false);
            return resp;
        }
        double wpa = waste / attendance;
        double reward = 0.04 - (wpa - 30.0) / 30.0;
        m.put("carbon_per_attendee", 1.2);
        m.put("waste_g_per_attendee", wpa);
        m.put("log_waste", Math.log1p(wpa));
        m.put("eligible_uptake", 0.99);
        m.put("total_portions_per_attendee", 3.5);
        m.put("c_ref", hasRef ? 1.25 : null);
        m.put("w_ref", hasRef ? 30.0 : null);
        m.put("uptake_ref", hasRef ? 0.99 : null);
        m.put("z_c", hasRef ? 0.04 : null);
        m.put("z_w", hasRef ? (wpa - 30.0) / 30.0 : null);
        m.put("reward_unclipped", hasRef ? reward : null);
        m.put("reward", hasRef ? reward : null);
        List<Map<String, Object>> fired = new ArrayList<>(nextEvents);
        nextEvents = new ArrayList<>();
        if (spikeAbove != null && wpa > spikeAbove) {
            Map<String, Object> deployed = (Map<String, Object>) req.get("deployed_candidate");
            List<String> nonNeutral = ((List<String>) deployed.get("generating_labels")).stream()
                    .filter(l -> !"P0".equals(l)).toList();
            fired.add(event(nonNeutral.isEmpty() ? "ALERT_ONLY" : "ROLLBACK", nonNeutral));
        }
        resp.put("eval_status", "OK");
        resp.put("metrics", m);
        resp.put("safety_events", fired);
        resp.put("force_p0_next", fired.stream().anyMatch(e -> "ROLLBACK".equals(e.get("action"))));
        resp.put("learner_update", hasRef);
        return resp;
    }

    @Override
    public Map<String, Object> fitReference(Map<String, Object> req) {
        fitCalls++;
        Map<String, Object> body = new HashMap<>();
        body.put("version", "ref-fake");
        body.put("fitted_on_meal_ids", List.of());
        return Map.of("status", "FITTED", "reference_model", body);
    }

    @Override
    @SuppressWarnings("unchecked")
    public Map<String, Object> forecast(Map<String, Object> req) {
        List<Map<String, Object>> preds = new ArrayList<>();
        for (Map<String, Object> item : (List<Map<String, Object>>) req.get("target_menu_items")) {
            preds.add(Map.of("menu_item_id", item.get("id"), "predicted_per_100", 10.0));
        }
        return Map.of("model_version", "fake", "placement_assumption", "NEUTRAL", "predictions", preds);
    }

    public static Map<String, Object> event(String action, List<String> cooldownLabels) {
        Map<String, Object> e = new HashMap<>();
        e.put("rule", "WASTE_SPIKE");
        e.put("observed_value", 4.2);
        e.put("threshold", 4.0);
        e.put("action", action);
        e.put("cooldown_labels", cooldownLabels);
        return e;
    }
}
'@

W "$test\workflow\CorrectionTest.java" @'
package com.sustainabledining.workflow;

import static org.assertj.core.api.Assertions.assertThat;
import static org.assertj.core.api.Assertions.within;
import static org.springframework.test.web.servlet.request.MockMvcRequestBuilders.*;
import static org.springframework.test.web.servlet.result.MockMvcResultMatchers.*;

import com.fasterxml.jackson.databind.ObjectMapper;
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
import java.util.Map;
import java.util.UUID;
import org.junit.jupiter.api.BeforeEach;
import org.junit.jupiter.api.Test;
import org.springframework.beans.factory.annotation.Autowired;
import org.springframework.boot.test.autoconfigure.web.servlet.AutoConfigureMockMvc;
import org.springframework.boot.test.context.SpringBootTest;
import org.springframework.context.annotation.Import;
import org.springframework.http.MediaType;
import org.springframework.test.context.ActiveProfiles;
import org.springframework.test.web.servlet.MockMvc;
import org.springframework.transaction.annotation.Transactional;

@SpringBootTest
@AutoConfigureMockMvc
@ActiveProfiles("test")
@Transactional
@Import(WorkflowTest.FakeConfig.class)
class CorrectionTest {
    static final String NORMAL = "24000";   // 30 g per attendee at 800 attendees
    static final String HIGH = "48000";     // 60 g per attendee

    @Autowired MockMvc mvc;
    @Autowired ObjectMapper mapper;
    @Autowired FakeMlGateway fake;
    @Autowired DishRepository dishes;
    @Autowired SemesterService semesters;
    @Autowired MealPeriodRepository meals;
    @Autowired MealService mealService;
    @Autowired WorkflowService workflow;
    @Autowired CorrectionService corrections;
    @Autowired CooldownRepository cooldowns;
    @Autowired MealMetricsRepository metrics;
    @Autowired SafetyEventRepository events;

    UUID semesterId;
    List<PlanItem> menu;

    @BeforeEach
    void setUp() {
        fake.reset();
        Dish chicken = dishes.save(new Dish("Chicken Curry", "non_veg", new BigDecimal("1.60"), new BigDecimal("150"), true));
        Dish paneer = dishes.save(new Dish("Paneer Masala", "paneer", new BigDecimal("0.90"), new BigDecimal("150"), true));
        Dish dal = dishes.save(new Dish("Dal Tadka", "pulse", new BigDecimal("0.35"), new BigDecimal("180"), true));
        Dish rice = dishes.save(new Dish("Rice", "staple", new BigDecimal("0.25"), new BigDecimal("200"), false));
        menu = List.of(new PlanItem(chicken.getId(), ItemRole.ELIGIBLE, 1), new PlanItem(paneer.getId(), ItemRole.ELIGIBLE, 2),
                new PlanItem(dal.getId(), ItemRole.ELIGIBLE, 3), new PlanItem(rice.getId(), ItemRole.FIXED, 4));
        semesterId = semesters.create(new CreateSemesterRequest("Corrections", SemesterMode.LIVE, LocalDate.of(2026, 7, 6),
                1000, null, null, null, null, null)).id();
    }

    private UUID mealId(int index) {
        return meals.findBySemesterIdAndMealIndex(semesterId, index).orElseThrow().getId();
    }

    private List<ObservedItem> items(UUID mealId) {
        return mealService.get(mealId).items().stream().map(i -> new ObservedItem(i.id(), 200, null)).toList();
    }

    private EvaluationView runMeal(int index, String waste) {
        UUID id = mealId(index);
        mealService.plan(id, new PlanRequest(820, menu));
        workflow.recommend(id);
        workflow.deploy(id, new DeployRequest(null, "tester", null));
        workflow.observe(id, new ObservationRequest(800, new BigDecimal(waste), items(id), "tester"), "MANUAL");
        return workflow.evaluate(id);
    }

    private void runMeals(int fromInclusive, int toExclusive) {
        for (int t = fromInclusive; t < toExclusive; t++) {
            runMeal(t, NORMAL);
        }
    }

    private CorrectionRequest correction(int index, String waste) {
        UUID id = mealId(index);
        return new CorrectionRequest(800, new BigDecimal(waste), items(id), "auditor", "scale was not tared");
    }

    private List<Cooldown> activeCooldowns() {
        return cooldowns.findBySemesterIdAndRemainingOccurrencesGreaterThan(semesterId, 0);
    }

    @Test
    void aCorrectionAddsARevisionAndRescoresThatMealAndLaterOnes() {
        runMeals(0, 45);                                             // 42 baseline + 3 warm-up meals
        CorrectionView view = corrections.correct(mealId(42), correction(42, HIGH));

        assertThat(view.revision()).isEqualTo(2);
        assertThat(view.replayedMeals()).isEqualTo(3);                // meals 42, 43, 44
        assertThat(view.changes()).hasSize(1);                        // only meal 42's reward changed
        assertThat(view.changes().get(0).rewardBefore()).isCloseTo(0.04, within(1e-9));
        assertThat(view.changes().get(0).rewardAfter()).isCloseTo(-0.96, within(1e-9));
        assertThat(metrics.findByMealIdAndSupersededFalse(mealId(42)).orElseThrow().getReward())
                .isCloseTo(-0.96, within(1e-9));
        List<MealMetrics> all42 = metrics.findByMealIdOrderByCreatedAtAsc(mealId(42));
        assertThat(all42).hasSize(2);
        assertThat(all42.stream().filter(MealMetrics::isSuperseded).count()).isEqualTo(1);   // the old row is kept
    }

    @Test
    @SuppressWarnings("unchecked")
    void theLearnerSeesTheCorrectedReward() {
        runMeals(0, 45);
        corrections.correct(mealId(42), correction(42, HIGH));
        UUID next = mealId(45);
        mealService.plan(next, new PlanRequest(820, menu));
        workflow.recommend(next);
        List<Map<String, Object>> log = (List<Map<String, Object>>) fake.lastRecommend.get("learner_log");
        assertThat(log).hasSize(3);
        assertThat(((Number) log.get(0).get("reward")).doubleValue()).isCloseTo(-0.96, within(1e-9));
    }

    @Test
    void correctingASpikeAwayLiftsTheCooldownAndTheForcedP0() {
        fake.spikeAbove = 50.0;
        runMeals(0, 42);
        runMeal(42, HIGH);                                           // warm-up breakfast with P2/P3: rollback
        assertThat(activeCooldowns()).hasSize(2);
        assertThat(meals.findById(mealId(45)).orElseThrow().isForceP0()).isTrue();

        CorrectionView view = corrections.correct(mealId(42), correction(42, NORMAL));

        assertThat(view.changes().get(0).safetyRulesBefore()).containsExactly("WASTE_SPIKE");
        assertThat(view.changes().get(0).safetyRulesAfter()).isEmpty();
        assertThat(view.activeCooldowns()).isEmpty();
        assertThat(view.forcedP0Meals()).isEmpty();
        assertThat(activeCooldowns()).isEmpty();
        assertThat(meals.findById(mealId(45)).orElseThrow().isForceP0()).isFalse();
        assertThat(events.findByMealIdAndSupersededFalse(mealId(42))).isEmpty();
    }

    @Test
    void correctingASpikeInRebuildsTheCooldownWithTheRightCountdown() {
        fake.spikeAbove = 50.0;
        runMeals(0, 46);                                             // meal 45 is the next breakfast after 42
        assertThat(activeCooldowns()).isEmpty();

        CorrectionView view = corrections.correct(mealId(42), correction(42, HIGH));

        // Breakfast 42 starts a 3-meal cooldown; breakfast 45 has already used one of them.
        assertThat(view.activeCooldowns()).hasSize(2)
                .allSatisfy(c -> assertThat(c.remainingOccurrences()).isEqualTo(2));
        assertThat(view.activeCooldowns()).allSatisfy(c -> assertThat(c.mealType()).isEqualTo(MealType.BREAKFAST));
        assertThat(view.forcedP0Meals()).isEmpty();                   // breakfast 45 was already served
        assertThat(meals.findById(mealId(48)).orElseThrow().isForceP0()).isFalse();
    }

    @Test
    void aCorrectionOnTheLatestMealForcesTheNextPlannedMealToP0() {
        fake.spikeAbove = 50.0;
        runMeals(0, 43);
        CorrectionView view = corrections.correct(mealId(42), correction(42, HIGH));
        assertThat(view.forcedP0Meals()).containsExactly(45);
        assertThat(meals.findById(mealId(45)).orElseThrow().isForceP0()).isTrue();
    }

    @Test
    void baselineMealsCanBeCorrectedOnlyBeforeTheReferenceIsFitted() throws Exception {
        runMeals(0, 3);
        CorrectionView early = corrections.correct(mealId(0), correction(0, HIGH));
        assertThat(early.replayedMeals()).isEqualTo(3);

        runMeals(3, 42);
        assertThat(semesters.get(semesterId).referenceFitted()).isTrue();
        mvc.perform(post("/api/meals/" + mealId(5) + "/observation/correction").contentType(MediaType.APPLICATION_JSON)
                        .content(mapper.writeValueAsString(correction(5, HIGH))))
                .andExpect(status().isConflict())
                .andExpect(jsonPath("$.error").value("REFERENCE_FROZEN"));
    }

    @Test
    void correctionsWaitUntilNoMealIsHalfway() throws Exception {
        runMeals(0, 2);
        UUID third = mealId(2);
        mealService.plan(third, new PlanRequest(820, menu));
        workflow.recommend(third);
        mvc.perform(post("/api/meals/" + mealId(0) + "/observation/correction").contentType(MediaType.APPLICATION_JSON)
                        .content(mapper.writeValueAsString(correction(0, HIGH))))
                .andExpect(status().isConflict())
                .andExpect(jsonPath("$.error").value("MEAL_IN_PROGRESS"));
    }

    @Test
    void onlyEvaluatedMealsCanBeCorrectedAndAReasonIsRequired() throws Exception {
        UUID first = mealId(0);
        mealService.plan(first, new PlanRequest(820, menu));
        mvc.perform(post("/api/meals/" + first + "/observation/correction").contentType(MediaType.APPLICATION_JSON)
                        .content(mapper.writeValueAsString(correction(0, HIGH))))
                .andExpect(status().isConflict())
                .andExpect(jsonPath("$.error").value("NOT_CORRECTABLE"));

        CorrectionRequest noReason = new CorrectionRequest(800, new BigDecimal(HIGH), items(first), "auditor", " ");
        mvc.perform(post("/api/meals/" + first + "/observation/correction").contentType(MediaType.APPLICATION_JSON)
                        .content(mapper.writeValueAsString(noReason)))
                .andExpect(status().isBadRequest())
                .andExpect(jsonPath("$.error").value("VALIDATION_FAILED"));
    }

    @Test
    void theObservationHistoryKeepsEveryRevision() throws Exception {
        runMeals(0, 1);
        mvc.perform(post("/api/meals/" + mealId(0) + "/observation/correction").contentType(MediaType.APPLICATION_JSON)
                        .content(mapper.writeValueAsString(correction(0, HIGH))))
                .andExpect(status().isOk())
                .andExpect(jsonPath("$.revision").value(2))
                .andExpect(jsonPath("$.replayedMeals").value(1));

        mvc.perform(get("/api/meals/" + mealId(0) + "/observations"))
                .andExpect(status().isOk())
                .andExpect(jsonPath("$.length()").value(2))
                .andExpect(jsonPath("$[0].revision").value(1))
                .andExpect(jsonPath("$[0].current").value(false))
                .andExpect(jsonPath("$[0].correctionReason").doesNotExist())
                .andExpect(jsonPath("$[1].aggregateWasteG").value(48000))
                .andExpect(jsonPath("$[1].correctionReason").value("scale was not tared"))
                .andExpect(jsonPath("$[1].current").value(true));
    }
}
'@

W "$test\workflow\ImportTest.java" @'
package com.sustainabledining.workflow;

import static org.assertj.core.api.Assertions.assertThat;
import static org.springframework.test.web.servlet.request.MockMvcRequestBuilders.*;
import static org.springframework.test.web.servlet.result.MockMvcResultMatchers.*;

import com.sustainabledining.catalog.Dish;
import com.sustainabledining.catalog.DishRepository;
import com.sustainabledining.meal.*;
import com.sustainabledining.meal.MealDtos.MealDetail;
import com.sustainabledining.semester.SemesterDtos.CreateSemesterRequest;
import com.sustainabledining.semester.SemesterMode;
import com.sustainabledining.semester.SemesterService;
import java.math.BigDecimal;
import java.nio.charset.StandardCharsets;
import java.time.LocalDate;
import java.util.List;
import java.util.UUID;
import org.junit.jupiter.api.BeforeEach;
import org.junit.jupiter.api.Test;
import org.springframework.beans.factory.annotation.Autowired;
import org.springframework.boot.test.autoconfigure.web.servlet.AutoConfigureMockMvc;
import org.springframework.boot.test.context.SpringBootTest;
import org.springframework.context.annotation.Import;
import org.springframework.mock.web.MockMultipartFile;
import org.springframework.test.context.ActiveProfiles;
import org.springframework.test.web.servlet.MockMvc;
import org.springframework.test.web.servlet.ResultActions;
import org.springframework.transaction.annotation.Transactional;

@SpringBootTest
@AutoConfigureMockMvc
@ActiveProfiles("test")
@Transactional
@Import(WorkflowTest.FakeConfig.class)
class ImportTest {
    static final List<String> DISHES = List.of("Chicken Curry", "paneer masala", "Dal Tadka", "Rice");   // mixed case on purpose
    static final List<String> TYPES = List.of("BREAKFAST", "LUNCH", "DINNER");

    @Autowired MockMvc mvc;
    @Autowired FakeMlGateway fake;
    @Autowired DishRepository dishes;
    @Autowired SemesterService semesters;
    @Autowired MealPeriodRepository meals;
    @Autowired MealService mealService;
    @Autowired ObservationRepository observations;

    UUID semesterId;

    @BeforeEach
    void setUp() {
        fake.reset();
        dishes.save(new Dish("Chicken Curry", "non_veg", new BigDecimal("1.60"), new BigDecimal("150"), true));
        dishes.save(new Dish("Paneer Masala", "paneer", new BigDecimal("0.90"), new BigDecimal("150"), true));
        dishes.save(new Dish("Dal Tadka", "pulse", new BigDecimal("0.35"), new BigDecimal("180"), true));
        dishes.save(new Dish("Rice", "staple", new BigDecimal("0.25"), new BigDecimal("200"), false));
        semesterId = semesters.create(new CreateSemesterRequest("Imports", SemesterMode.LIVE, LocalDate.of(2026, 7, 6),
                1000, null, null, null, null, null)).id();
    }

    /** Menus for the first `days` days: three curries in slots 1-3 and rice (role left blank, so FIXED) in slot 4. */
    static String menusCsv(int days) {
        StringBuilder sb = new StringBuilder("date,meal_type,dish,slot,expected_attendance,role\r\n");
        for (int d = 0; d < days; d++) {
            String date = LocalDate.of(2026, 7, 6).plusDays(d).toString();
            for (String type : TYPES) {
                for (int i = 0; i < DISHES.size(); i++) {
                    sb.append(date).append(',').append(type).append(',').append(DISHES.get(i)).append(',')
                            .append(i + 1).append(",820,\r\n");
                }
            }
        }
        return sb.toString();
    }

    static String observationsCsv(int days) {
        StringBuilder sb = new StringBuilder("date,meal_type,dish,portions_taken,waste_g,attendance,total_waste_g\n");
        for (int d = 0; d < days; d++) {
            String date = LocalDate.of(2026, 7, 6).plusDays(d).toString();
            for (String type : TYPES) {
                for (String dish : DISHES) {
                    sb.append(date).append(',').append(type).append(",\"").append(dish).append("\",200,,800,24000\n");
                }
            }
        }
        return sb.toString();
    }

    private ResultActions postCsv(String kind, String csv, String... params) throws Exception {
        var req = post("/api/semesters/" + semesterId + "/import/" + kind).contentType("text/csv")
                .content(csv.getBytes(StandardCharsets.UTF_8));
        for (int i = 0; i + 1 < params.length; i += 2) {
            req = req.param(params[i], params[i + 1]);
        }
        return mvc.perform(req);
    }

    private MealDetail meal(int index) {
        return mealService.get(meals.findBySemesterIdAndMealIndex(semesterId, index).orElseThrow().getId());
    }

    @Test
    void aMenuFilePlansEveryMealItNames() throws Exception {
        postCsv("menus", menusCsv(2))
                .andExpect(status().isOk())
                .andExpect(jsonPath("$.rowsRead").value(24))
                .andExpect(jsonPath("$.mealsAffected").value(6))
                .andExpect(jsonPath("$.meals[0].action").value("PLANNED"));

        MealDetail first = meal(0);
        assertThat(first.items()).hasSize(4);
        assertThat(first.expectedAttendance()).isEqualTo(820);
        assertThat(first.items().get(3).dishName()).isEqualTo("Rice");
        assertThat(first.items().get(3).role()).isEqualTo(ItemRole.FIXED);   // from the dish default
        assertThat(meal(6).items()).isEmpty();                                // day 3 was not in the file
    }

    @Test
    void anUnknownDishRejectsTheWholeFileWithItsLineNumber() throws Exception {
        String csv = menusCsv(1) + "2026-07-06,DINNER,Biryani,5,820,\r\n";
        postCsv("menus", csv)
                .andExpect(status().isUnprocessableEntity())
                .andExpect(jsonPath("$.error").value("IMPORT_INVALID"))
                .andExpect(jsonPath("$.details[0].field").value("line 14: dish"));
        assertThat(meal(0).items()).isEmpty();
    }

    @Test
    void aDryRunChecksButSavesNothing() throws Exception {
        postCsv("menus", menusCsv(1), "dryRun", "true")
                .andExpect(status().isOk())
                .andExpect(jsonPath("$.dryRun").value(true))
                .andExpect(jsonPath("$.meals[0].action").value("WOULD_PLAN"));
        assertThat(meal(0).items()).isEmpty();
    }

    @Test
    void aFormUploadWorksToo() throws Exception {
        MockMultipartFile file = new MockMultipartFile("file", "menus.csv", "text/csv",
                menusCsv(1).getBytes(StandardCharsets.UTF_8));
        mvc.perform(multipart("/api/semesters/" + semesterId + "/import/menus").file(file))
                .andExpect(status().isOk())
                .andExpect(jsonPath("$.mealsAffected").value(3));
        assertThat(meal(2).items()).hasSize(4);
    }

    @Test
    void baselineObservationsAreDeployedNeutralObservedAndEvaluated() throws Exception {
        postCsv("menus", menusCsv(2)).andExpect(status().isOk());
        postCsv("observations", observationsCsv(2), "enteredBy", "mess-office")
                .andExpect(status().isOk())
                .andExpect(jsonPath("$.mealsAffected").value(6))
                .andExpect(jsonPath("$.meals[0].action").value("DEPLOYED_NEUTRAL_AND_OBSERVED"))
                .andExpect(jsonPath("$.meals[5].state").value("EVALUATED"));

        assertThat(meal(5).state()).isEqualTo(MealState.EVALUATED);
        assertThat(meal(6).state()).isEqualTo(MealState.PLANNED);
        Observation obs = observations.findFirstByMealIdOrderByRevisionDesc(meal(0).id()).orElseThrow();
        assertThat(obs.getSource()).isEqualTo("CSV");
        assertThat(obs.getEnteredBy()).isEqualTo("mess-office");
        assertThat(obs.getItems()).hasSize(4);
        assertThat(fake.lastRecommend.get("phase")).isEqualTo("BASELINE");
    }

    @Test
    void observationsMustMatchTheMenuAndAgreeWithinAMeal() throws Exception {
        postCsv("menus", menusCsv(1)).andExpect(status().isOk());
        String csv = "date,meal_type,dish,portions_taken,attendance,total_waste_g\n"
                + "2026-07-06,BREAKFAST,Chicken Curry,200,800,24000\n"
                + "2026-07-06,BREAKFAST,Paneer Masala,200,800,24000\n"
                + "2026-07-06,BREAKFAST,Dal Tadka,200,799,24000\n"      // attendance disagrees
                + "2026-07-06,BREAKFAST,Fish Curry,10,800,24000\n";     // not on the menu, and Rice is missing
        postCsv("observations", csv)
                .andExpect(status().isUnprocessableEntity())
                .andExpect(jsonPath("$.error").value("IMPORT_INVALID"))
                .andExpect(jsonPath("$.details.length()").value(3));
        assertThat(meal(0).state()).isEqualTo(MealState.PLANNED);
    }

    @Test
    void anEvaluatedMealPointsToTheCorrectionEndpoint() throws Exception {
        postCsv("menus", menusCsv(1)).andExpect(status().isOk());
        postCsv("observations", observationsCsv(1)).andExpect(status().isOk());
        postCsv("observations", observationsCsv(1))
                .andExpect(status().isUnprocessableEntity())
                .andExpect(jsonPath("$.details[0].message").value(org.hamcrest.Matchers.containsString("/observation/correction")));
    }

    @Test
    void malformedCsvIsReported() throws Exception {
        postCsv("menus", "date,meal_type,dish,slot,expected_attendance\n2026-07-06,BREAKFAST,\"Rice,4,820\n")
                .andExpect(status().isUnprocessableEntity())
                .andExpect(jsonPath("$.error").value("CSV_MALFORMED"));
        postCsv("menus", "date,dish\n2026-07-06,Rice\n")
                .andExpect(status().isUnprocessableEntity())
                .andExpect(jsonPath("$.error").value("IMPORT_INVALID"))
                .andExpect(jsonPath("$.details.length()").value(3));   // meal_type, slot, expected_attendance
    }

    @Test
    void demoSemestersCannotImport() throws Exception {
        UUID demo = semesters.create(new CreateSemesterRequest("Demo", SemesterMode.SIMULATED_DEMO, LocalDate.of(2026, 7, 6),
                1000, null, null, null, 1, "SUCCESSFUL_NUDGING")).id();
        mvc.perform(post("/api/semesters/" + demo + "/import/menus").contentType("text/csv")
                        .content(menusCsv(1).getBytes(StandardCharsets.UTF_8)))
                .andExpect(status().isConflict())
                .andExpect(jsonPath("$.error").value("NOT_LIVE"));
    }
}
'@

W "..\tools\make_sample_csv.py" @'
"""Writes sample CSV files for a LIVE semester, generated by the simulator, so the CSV import can be tried end to end.

    .venv\\Scripts\\python tools\\make_sample_csv.py                      (baseline: meals 0-41)
    .venv\\Scripts\\python tools\\make_sample_csv.py --meals 9 --seed 7

Writes samples/menus.csv and samples/observations.csv. Every meal is served in the neutral (P0) layout, which is
what the import does for baseline meals. Unless --no-dishes is given, it also adds the simulator's dishes to the
backend's dish catalogue through the API (dishes that already exist are skipped), because menu rows refer to dishes
by name. The backend must be running for that step.
"""
import argparse
import csv
import json
import pathlib
import sys
import urllib.error
import urllib.request

ROOT = pathlib.Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "python"))

from simulator.catalogue import DISHES, dish_id  # noqa: E402
from simulator.mess import MessSimulator  # noqa: E402


def add_dishes(api: str) -> None:
    added = skipped = 0
    for name, d in DISHES.items():
        body = json.dumps({"name": name, "category": d.category, "carbonKgPerServing": d.carbon_kg,
                           "portionMassG": d.portion_g, "eligibleByDefault": d.role == "ELIGIBLE"}).encode()
        req = urllib.request.Request(api.rstrip("/") + "/api/dishes", data=body, method="POST",
                                     headers={"Content-Type": "application/json"})
        try:
            urllib.request.urlopen(req, timeout=10).close()
            added += 1
        except urllib.error.HTTPError as e:
            if e.code != 409:
                raise SystemExit(f"adding dish {name} failed: HTTP {e.code} {e.read().decode(errors='replace')}")
            skipped += 1
        except urllib.error.URLError as e:
            raise SystemExit(f"cannot reach the backend at {api} ({e.reason}); start it or use --no-dishes")
    print(f"dishes: {added} added, {skipped} already in the catalogue")


def main() -> None:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--seed", type=int, default=100)
    ap.add_argument("--scenario", default="SUCCESSFUL_NUDGING")
    ap.add_argument("--meals", type=int, default=42, help="how many meals from the start (default: the baseline)")
    ap.add_argument("--out", default=str(ROOT / "samples"))
    ap.add_argument("--api", default="http://localhost:8080")
    ap.add_argument("--no-dishes", action="store_true")
    args = ap.parse_args()

    config = json.loads((ROOT / "config" / "experiment_config.v1.json").read_text(encoding="utf-8"))
    sim = MessSimulator(args.seed, args.scenario, config)
    names = {dish_id(n): n for n in DISHES}
    out = pathlib.Path(args.out)
    out.mkdir(parents=True, exist_ok=True)

    with open(out / "menus.csv", "w", newline="", encoding="utf-8") as fm, \
            open(out / "observations.csv", "w", newline="", encoding="utf-8") as fo:
        menus, obs_out = csv.writer(fm), csv.writer(fo)
        menus.writerow(["date", "meal_type", "dish", "slot", "expected_attendance", "role"])
        obs_out.writerow(["date", "meal_type", "dish", "portions_taken", "waste_g", "attendance", "total_waste_g"])
        for t in range(min(args.meals, sim.n_meals)):
            spec = sim.meal_spec(t)
            meal = spec["meal"]
            items = sorted(spec["menu_items"], key=lambda i: i["standard_slot"])
            by_id = {i["id"]: i for i in items}
            for i in items:
                menus.writerow([meal["date"], meal["meal_type"], names[i["dish_id"]], i["standard_slot"],
                                meal["expected_attendance"], i["role"]])
            neutral = [i["id"] for i in items if i["role"] == "ELIGIBLE"]
            observation, _truth = sim.step(t, neutral)
            for o in observation["item_outcomes"]:
                waste = "" if o.get("waste_g") is None else o["waste_g"]
                obs_out.writerow([meal["date"], meal["meal_type"], names[by_id[o["menu_item_id"]]["dish_id"]],
                                  o["portions_taken"], waste, observation["actual_attendance"],
                                  observation["aggregate_waste_g"]])
    print(f"wrote {out / 'menus.csv'} and {out / 'observations.csv'} ({min(args.meals, sim.n_meals)} meals)")
    if not args.no_dishes:
        add_dishes(args.api)


if __name__ == "__main__":
    main()
'@


Write-Host ""
Write-Host "Done. Now run:  mvn clean test   (expect 57 tests)"
