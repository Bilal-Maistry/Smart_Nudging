# create_6c.ps1 - M6c: ML/simulator gateways, recommend -> deploy -> observe -> evaluate workflow,
# safety events, cooldowns, forced P0, automatic reference fit, forecasting, demo runner.
# Put this file in C:\Games\sustainable-dining\backend and run:
#   powershell -ExecutionPolicy Bypass -File .\create_6c.ps1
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

# ======================= migration =======================
W "src\main\resources\db\migration\V2__ordering_hash_varchar.sql" @'
-- char(64) is reported as bpchar, which Hibernate maps awkwardly; varchar(64) holds the same sha256 hex.
ALTER TABLE candidate_layout ALTER COLUMN ordering_hash TYPE varchar(64);
'@

# ======================= gateways to the Python services =======================
W "$main\integration\MlGateway.java" @'
package com.sustainabledining.integration;

import java.util.Map;

/** The Python ML service. Requests and responses are the JSON contracts in contracts/schemas (snake_case). */
public interface MlGateway {
    Map<String, Object> recommend(Map<String, Object> request);
    Map<String, Object> evaluate(Map<String, Object> request);
    Map<String, Object> fitReference(Map<String, Object> request);
    Map<String, Object> forecast(Map<String, Object> request);
}
'@

W "$main\integration\SimGateway.java" @'
package com.sustainabledining.integration;

import java.util.Map;

/** The demo-only simulator service. */
public interface SimGateway {
    Map<String, Object> mealSpec(int seed, String scenario, int mealIndex);
    /** Throws SimOutOfOrderException if the simulator is not at this meal (e.g. it was restarted). */
    Map<String, Object> outcome(Map<String, Object> request);
    void reset(int seed, String scenario);
}
'@

W "$main\integration\SimOutOfOrderException.java" @'
package com.sustainabledining.integration;

public class SimOutOfOrderException extends RuntimeException {
    public SimOutOfOrderException(String message) {
        super(message);
    }
}
'@

W "$main\integration\HttpMlGateway.java" @'
package com.sustainabledining.integration;

import com.sustainabledining.common.ApiException;
import java.util.List;
import java.util.Map;
import org.springframework.beans.factory.annotation.Value;
import org.springframework.core.ParameterizedTypeReference;
import org.springframework.http.HttpStatus;
import org.springframework.http.MediaType;
import org.springframework.stereotype.Component;
import org.springframework.web.client.ResourceAccessException;
import org.springframework.web.client.RestClient;
import org.springframework.web.client.RestClientResponseException;

@Component
public class HttpMlGateway implements MlGateway {
    private static final ParameterizedTypeReference<Map<String, Object>> MAP = new ParameterizedTypeReference<>() {};
    private final RestClient client;
    private final String baseUrl;

    public HttpMlGateway(RestClient.Builder builder, @Value("${dining.ml-service-url}") String baseUrl) {
        this.baseUrl = baseUrl;
        this.client = builder.baseUrl(baseUrl).build();
    }

    @Override public Map<String, Object> recommend(Map<String, Object> r) { return post("/recommend", r); }
    @Override public Map<String, Object> evaluate(Map<String, Object> r) { return post("/evaluate", r); }
    @Override public Map<String, Object> fitReference(Map<String, Object> r) { return post("/reference/fit", r); }
    @Override public Map<String, Object> forecast(Map<String, Object> r) { return post("/forecast", r); }

    private Map<String, Object> post(String path, Map<String, Object> body) {
        try {
            return client.post().uri(path).contentType(MediaType.APPLICATION_JSON).body(body).retrieve().body(MAP);
        } catch (RestClientResponseException e) {
            throw new ApiException(HttpStatus.BAD_GATEWAY, "ML_SERVICE_ERROR",
                    "ML service " + path + " returned " + e.getStatusCode().value() + ": " + e.getResponseBodyAsString(),
                    List.of());
        } catch (ResourceAccessException e) {
            throw new ApiException(HttpStatus.SERVICE_UNAVAILABLE, "ML_SERVICE_UNAVAILABLE",
                    "cannot reach the ML service at " + baseUrl + " (is uvicorn running?)", List.of());
        }
    }
}
'@

W "$main\integration\HttpSimGateway.java" @'
package com.sustainabledining.integration;

import com.sustainabledining.common.ApiException;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import org.springframework.beans.factory.annotation.Value;
import org.springframework.core.ParameterizedTypeReference;
import org.springframework.http.HttpStatus;
import org.springframework.http.MediaType;
import org.springframework.stereotype.Component;
import org.springframework.web.client.ResourceAccessException;
import org.springframework.web.client.RestClient;
import org.springframework.web.client.RestClientResponseException;

@Component
public class HttpSimGateway implements SimGateway {
    private static final ParameterizedTypeReference<Map<String, Object>> MAP = new ParameterizedTypeReference<>() {};
    private final RestClient client;
    private final String baseUrl;

    public HttpSimGateway(RestClient.Builder builder, @Value("${dining.sim-service-url}") String baseUrl) {
        this.baseUrl = baseUrl;
        this.client = builder.baseUrl(baseUrl).build();
    }

    @Override
    public Map<String, Object> mealSpec(int seed, String scenario, int mealIndex) {
        Map<String, Object> body = new LinkedHashMap<>();
        body.put("seed", seed);
        body.put("scenario", scenario);
        body.put("meal_index", mealIndex);
        return post("/simulate/meal-spec", body);
    }

    @Override
    public Map<String, Object> outcome(Map<String, Object> request) {
        return post("/simulate/outcome", request);
    }

    @Override
    public void reset(int seed, String scenario) {
        Map<String, Object> body = new LinkedHashMap<>();
        body.put("seed", seed);
        body.put("scenario", scenario);
        post("/simulate/reset", body);
    }

    private Map<String, Object> post(String path, Map<String, Object> body) {
        try {
            return client.post().uri(path).contentType(MediaType.APPLICATION_JSON).body(body).retrieve().body(MAP);
        } catch (RestClientResponseException e) {
            if (e.getStatusCode().value() == 409) {
                throw new SimOutOfOrderException(e.getResponseBodyAsString());
            }
            throw new ApiException(HttpStatus.BAD_GATEWAY, "SIM_SERVICE_ERROR",
                    "simulator " + path + " returned " + e.getStatusCode().value() + ": " + e.getResponseBodyAsString(),
                    List.of());
        } catch (ResourceAccessException e) {
            throw new ApiException(HttpStatus.SERVICE_UNAVAILABLE, "SIM_SERVICE_UNAVAILABLE",
                    "cannot reach the simulator at " + baseUrl + " (is uvicorn running?)", List.of());
        }
    }
}
'@

# ======================= catalogue additions =======================
W "$main\catalog\CarbonScorer.java" @'
package com.sustainabledining.catalog;

import java.math.BigDecimal;
import java.math.RoundingMode;
import java.util.List;
import org.springframework.stereotype.Component;

/** Carbon score c_i in [0, 1], normalised against the WHOLE catalogue's range (not the current meal). */
@Component
public class CarbonScorer {
    private final DishRepository dishes;

    public CarbonScorer(DishRepository dishes) {
        this.dishes = dishes;
    }

    public record Range(BigDecimal min, BigDecimal max) {
        public BigDecimal score(BigDecimal carbon) {
            BigDecimal span = max.subtract(min);
            if (span.signum() <= 0) {
                return BigDecimal.ZERO.setScale(6);
            }
            BigDecimal s = carbon.subtract(min).divide(span, 6, RoundingMode.HALF_UP);
            if (s.signum() < 0) return BigDecimal.ZERO.setScale(6);
            if (s.compareTo(BigDecimal.ONE) > 0) return BigDecimal.ONE.setScale(6);
            return s;
        }
    }

    public Range currentRange() {
        List<BigDecimal> values = dishes.findAll().stream().map(Dish::getCarbonKgPerServing).toList();
        if (values.isEmpty()) {
            return new Range(BigDecimal.ZERO, BigDecimal.ZERO);
        }
        return new Range(values.stream().min(BigDecimal::compareTo).orElseThrow(),
                values.stream().max(BigDecimal::compareTo).orElseThrow());
    }

    /** Median carbon score over the whole catalogue: items below it count as low-carbon (context feature 8). */
    public BigDecimal median() {
        Range range = currentRange();
        List<BigDecimal> scores = dishes.findAll().stream()
                .map(d -> range.score(d.getCarbonKgPerServing())).sorted().toList();
        if (scores.isEmpty()) {
            return BigDecimal.ZERO;
        }
        int n = scores.size();
        return n % 2 == 1 ? scores.get(n / 2)
                : scores.get(n / 2 - 1).add(scores.get(n / 2)).divide(BigDecimal.valueOf(2), 6, RoundingMode.HALF_UP);
    }
}
'@

# ======================= meal repository / service (extended) =======================
W "$main\meal\MealPeriodRepository.java" @'
package com.sustainabledining.meal;

import java.util.List;
import java.util.Optional;
import java.util.UUID;
import org.springframework.data.jpa.repository.JpaRepository;

public interface MealPeriodRepository extends JpaRepository<MealPeriod, UUID> {
    List<MealPeriod> findBySemesterIdOrderByMealIndexAsc(UUID semesterId);
    List<MealPeriod> findBySemesterIdAndStateOrderByMealIndexAsc(UUID semesterId, MealState state);
    List<MealPeriod> findBySemesterIdAndPhaseOrderByMealIndexAsc(UUID semesterId, Phase phase);
    List<MealPeriod> findBySemesterIdAndMealIndexLessThanOrderByMealIndexAsc(UUID semesterId, int mealIndex);
    Optional<MealPeriod> findBySemesterIdAndMealIndex(UUID semesterId, int mealIndex);
    Optional<MealPeriod> findFirstBySemesterIdAndStateNotOrderByMealIndexAsc(UUID semesterId, MealState state);
    Optional<MealPeriod> findFirstBySemesterIdAndMealTypeAndMealIndexGreaterThanOrderByMealIndexAsc(
            UUID semesterId, MealType mealType, int mealIndex);
    boolean existsBySemesterIdAndMealIndexLessThanAndStateNot(UUID semesterId, int mealIndex, MealState state);
    long countBySemesterId(UUID semesterId);
    long countBySemesterIdAndPhase(UUID semesterId, Phase phase);
    long countBySemesterIdAndPhaseAndMealTypeAndMealIndexLessThan(UUID semesterId, Phase phase, MealType mealType,
                                                                    int mealIndex);
}
'@

W "$main\meal\MealService.java" @'
package com.sustainabledining.meal;

import com.sustainabledining.catalog.CarbonScorer;
import com.sustainabledining.catalog.Dish;
import com.sustainabledining.catalog.DishRepository;
import com.sustainabledining.common.ApiError;
import com.sustainabledining.common.ApiException;
import com.sustainabledining.meal.MealDtos.*;
import com.sustainabledining.semester.Semester;
import com.sustainabledining.semester.SemesterRepository;
import com.sustainabledining.semester.ServingSlot;
import com.sustainabledining.semester.ServingSlotRepository;
import java.math.BigDecimal;
import java.math.RoundingMode;
import java.util.*;
import java.util.stream.Collectors;
import org.springframework.http.HttpStatus;
import org.springframework.stereotype.Service;
import org.springframework.transaction.annotation.Transactional;

@Service
@Transactional
public class MealService {
    private final MealPeriodRepository meals;
    private final SemesterRepository semesters;
    private final ServingSlotRepository slots;
    private final DishRepository dishes;
    private final CarbonScorer scorer;

    public MealService(MealPeriodRepository meals, SemesterRepository semesters, ServingSlotRepository slots,
                       DishRepository dishes, CarbonScorer scorer) {
        this.meals = meals;
        this.semesters = semesters;
        this.slots = slots;
        this.dishes = dishes;
        this.scorer = scorer;
    }

    @Transactional(readOnly = true)
    public List<MealSummary> list(UUID semesterId, MealState state) {
        if (!semesters.existsById(semesterId)) {
            throw ApiException.notFound("semester", semesterId);
        }
        List<MealPeriod> list = state == null
                ? meals.findBySemesterIdOrderByMealIndexAsc(semesterId)
                : meals.findBySemesterIdAndStateOrderByMealIndexAsc(semesterId, state);
        return list.stream().map(MealService::toSummary).toList();
    }

    @Transactional(readOnly = true)
    public MealDetail get(UUID mealId) {
        return toDetail(load(mealId));
    }

    @Transactional(readOnly = true)
    public MealDetail next(UUID semesterId) {
        if (!semesters.existsById(semesterId)) {
            throw ApiException.notFound("semester", semesterId);
        }
        return meals.findFirstBySemesterIdAndStateNotOrderByMealIndexAsc(semesterId, MealState.EVALUATED)
                .map(MealService::toDetail)
                .orElseThrow(() -> new ApiException(HttpStatus.NOT_FOUND, "SEMESTER_COMPLETE",
                        "every meal in this semester has been evaluated", List.of()));
    }

    @Transactional(readOnly = true)
    public MealPeriod load(UUID mealId) {
        return meals.findById(mealId).orElseThrow(() -> ApiException.notFound("meal", mealId));
    }

    /** Meals run strictly in order, so the learner always sees a complete history. */
    @Transactional(readOnly = true)
    public void assertEarlierMealsEvaluated(MealPeriod meal) {
        if (meals.existsBySemesterIdAndMealIndexLessThanAndStateNot(
                meal.getSemester().getId(), meal.getMealIndex(), MealState.EVALUATED)) {
            throw ApiException.conflict("OUT_OF_ORDER",
                    "every earlier meal must be EVALUATED before meal " + meal.getMealIndex() + " can proceed");
        }
    }

    /** Saves (or replaces) the menu and expected attendance. Only allowed while the meal is PLANNED. */
    public MealDetail plan(UUID mealId, PlanRequest request) {
        MealPeriod meal = loadPlannable(mealId);
        Semester semester = meal.getSemester();
        List<ApiError.Detail> errors = new ArrayList<>();

        if (request.expectedAttendance() > semester.getEnrolledStudents()) {
            errors.add(new ApiError.Detail("expectedAttendance",
                    "cannot exceed enrolled students (" + semester.getEnrolledStudents() + ")"));
        }
        Map<Integer, ServingSlot> slotByIndex = slots.findBySemesterIdOrderBySlotIndexAsc(semester.getId()).stream()
                .collect(Collectors.toMap(ServingSlot::getSlotIndex, s -> s));
        Set<Integer> usedSlots = new HashSet<>();
        Set<UUID> usedDishes = new HashSet<>();
        Map<UUID, Dish> dishById = new HashMap<>();

        for (int i = 0; i < request.items().size(); i++) {
            PlanItem item = request.items().get(i);
            String field = "items[" + i + "]";
            ServingSlot slot = slotByIndex.get(item.standardSlot());
            if (slot == null) {
                errors.add(new ApiError.Detail(field + ".standardSlot", "slot " + item.standardSlot() + " does not exist"));
            } else if (slot.isEligibleSlot() != (item.role() == ItemRole.ELIGIBLE)) {
                errors.add(new ApiError.Detail(field + ".role", item.role() == ItemRole.ELIGIBLE
                        ? "eligible items must be in an eligible slot" : "fixed items must be in a fixed slot"));
            }
            if (!usedSlots.add(item.standardSlot())) {
                errors.add(new ApiError.Detail(field + ".standardSlot", "slot " + item.standardSlot() + " is used twice"));
            }
            if (!usedDishes.add(item.dishId())) {
                errors.add(new ApiError.Detail(field + ".dishId", "dish is listed twice"));
            }
            Optional<Dish> dish = dishes.findById(item.dishId());
            if (dish.isEmpty()) {
                errors.add(new ApiError.Detail(field + ".dishId", "unknown dish"));
            } else if (!dish.get().isActive()) {
                errors.add(new ApiError.Detail(field + ".dishId", "dish is inactive"));
            } else {
                dishById.put(item.dishId(), dish.get());
            }
        }
        if (!errors.isEmpty()) {
            throw new ApiException(HttpStatus.UNPROCESSABLE_ENTITY, "INVALID_MENU", "the menu is not valid", errors);
        }

        clearMenu(meal);
        CarbonScorer.Range range = scorer.currentRange();
        for (PlanItem item : request.items()) {
            Dish dish = dishById.get(item.dishId());
            meal.getMenuItems().add(new MenuItem(meal, dish, item.role(), item.standardSlot(),
                    dish.getCarbonKgPerServing(), dish.getPortionMassG(), range.score(dish.getCarbonKgPerServing())));
        }
        meal.setExpectedAttendance(request.expectedAttendance());
        meals.saveAndFlush(meal);
        return toDetail(meal);
    }

    /**
     * Demo mode: copy the simulator's menu exactly (its carbon scores, snapshots and expected attendance),
     * creating catalogue dishes by name if they do not exist yet.
     */
    @SuppressWarnings("unchecked")
    public MealDetail planFromSimulator(UUID mealId, Map<String, Object> spec) {
        MealPeriod meal = loadPlannable(mealId);
        Map<String, Object> simMeal = (Map<String, Object>) spec.get("meal");
        Map<String, Object> names = (Map<String, Object>) spec.get("dish_names");
        clearMenu(meal);
        for (Object o : (List<Object>) spec.get("menu_items")) {
            Map<String, Object> it = (Map<String, Object>) o;
            String name = String.valueOf(names.get(String.valueOf(it.get("dish_id"))));
            BigDecimal carbon = new BigDecimal(String.valueOf(it.get("carbon_factor_snapshot")));
            BigDecimal mass = new BigDecimal(String.valueOf(it.get("portion_mass_snapshot")));
            BigDecimal score = new BigDecimal(String.valueOf(it.get("carbon_score"))).setScale(6, RoundingMode.HALF_UP);
            ItemRole role = ItemRole.valueOf(String.valueOf(it.get("role")));
            Dish dish = dishes.findByNameIgnoreCase(name).orElseGet(() -> dishes.save(
                    new Dish(name, String.valueOf(it.get("category")), carbon, mass, role == ItemRole.ELIGIBLE)));
            meal.getMenuItems().add(new MenuItem(meal, dish, role, ((Number) it.get("standard_slot")).intValue(),
                    carbon, mass, score));
        }
        meal.setExpectedAttendance(((Number) simMeal.get("expected_attendance")).intValue());
        meals.saveAndFlush(meal);
        return toDetail(meal);
    }

    private MealPeriod loadPlannable(UUID mealId) {
        MealPeriod meal = load(mealId);
        if (meal.getState() != MealState.PLANNED) {
            throw ApiException.conflict("NOT_PLANNABLE",
                    "the menu can only be changed while the meal is PLANNED (it is " + meal.getState() + ")");
        }
        return meal;
    }

    /** Delete old rows BEFORE inserting new ones, or the unique (meal_id, standard_slot) constraint fires. */
    private void clearMenu(MealPeriod meal) {
        meal.getMenuItems().clear();
        meals.saveAndFlush(meal);
    }

    static MealSummary toSummary(MealPeriod m) {
        return new MealSummary(m.getId(), m.getMealIndex(), m.getMealDate(), m.getMealType(), m.getPhase(),
                m.getState(), m.getExpectedAttendance());
    }

    public static MealDetail toDetail(MealPeriod m) {
        List<MenuItemResponse> items = m.getMenuItems().stream()
                .sorted(Comparator.comparingInt(MenuItem::getStandardSlot))
                .map(i -> new MenuItemResponse(i.getId(), i.getDish().getId(), i.getDish().getName(),
                        i.getDish().getCategory(), i.getRole(), i.getStandardSlot(), i.getCarbonFactorSnapshot(),
                        i.getPortionMassSnapshot(), i.getCarbonScore()))
                .toList();
        return new MealDetail(m.getId(), m.getSemester().getId(), m.getMealIndex(), m.getMealDate(), m.getMealType(),
                m.getPhase(), m.getState(), m.getEvalStatus(), m.isForceP0(), m.getExpectedAttendance(), items);
    }
}
'@

# ======================= workflow entities =======================
W "$main\workflow\ReferenceModelEntity.java" @'
package com.sustainabledining.workflow;

import com.sustainabledining.semester.Semester;
import jakarta.persistence.*;
import java.time.OffsetDateTime;
import java.util.Map;
import java.util.UUID;
import org.hibernate.annotations.JdbcTypeCode;
import org.hibernate.type.SqlTypes;

/** The frozen neutral reference, fitted once at the end of the baseline. Body = reference_model contract. */
@Entity
@Table(name = "reference_model")
public class ReferenceModelEntity {
    @Id
    @GeneratedValue(strategy = GenerationType.UUID)
    private UUID id;

    @ManyToOne(fetch = FetchType.LAZY, optional = false)
    @JoinColumn(name = "semester_id", nullable = false, unique = true)
    private Semester semester;

    @Column(nullable = false, length = 40)
    private String version;

    @JdbcTypeCode(SqlTypes.JSON)
    @Column(nullable = false, columnDefinition = "jsonb")
    private Map<String, Object> body;

    @Column(name = "created_at", nullable = false, updatable = false)
    private OffsetDateTime createdAt;

    protected ReferenceModelEntity() {}

    public ReferenceModelEntity(Semester semester, String version, Map<String, Object> body) {
        this.semester = semester;
        this.version = version;
        this.body = body;
    }

    @PrePersist
    void onCreate() { createdAt = OffsetDateTime.now(); }

    public UUID getId() { return id; }
    public Semester getSemester() { return semester; }
    public String getVersion() { return version; }
    public Map<String, Object> getBody() { return body; }
}
'@

W "$main\workflow\CandidateLayout.java" @'
package com.sustainabledining.workflow;

import com.sustainabledining.meal.MealPeriod;
import jakarta.persistence.*;
import java.time.OffsetDateTime;
import java.util.List;
import java.util.UUID;
import org.hibernate.annotations.JdbcTypeCode;
import org.hibernate.type.SqlTypes;

/** One DISTINCT layout the ML service generated for a meal (policies producing the same layout are merged). */
@Entity
@Table(name = "candidate_layout")
public class CandidateLayout {
    @Id
    @GeneratedValue(strategy = GenerationType.UUID)
    private UUID id;

    @ManyToOne(fetch = FetchType.LAZY, optional = false)
    @JoinColumn(name = "meal_id", nullable = false)
    private MealPeriod meal;

    @JdbcTypeCode(SqlTypes.JSON)
    @Column(nullable = false, columnDefinition = "jsonb")
    private List<String> ordering;

    @Column(name = "ordering_hash", nullable = false, length = 64)
    private String orderingHash;

    @JdbcTypeCode(SqlTypes.JSON)
    @Column(name = "generating_labels", nullable = false, columnDefinition = "jsonb")
    private List<String> generatingLabels;

    @Column(nullable = false)
    private double d;

    @Column(nullable = false)
    private double m;

    @JdbcTypeCode(SqlTypes.JSON)
    @Column(nullable = false, columnDefinition = "jsonb")
    private List<Double> phi;

    @Column(name = "pred_mean")
    private Double predMean;

    private Double bonus;

    @Column(name = "ucb_score")
    private Double ucbScore;

    @Column(name = "excluded_by_cooldown", nullable = false)
    private boolean excludedByCooldown;

    @Column(nullable = false)
    private boolean superseded;

    @Column(name = "created_at", nullable = false, updatable = false)
    private OffsetDateTime createdAt;

    protected CandidateLayout() {}

    public CandidateLayout(MealPeriod meal, List<String> ordering, String orderingHash, List<String> generatingLabels,
                           double d, double m, List<Double> phi, Double predMean, Double bonus, Double ucbScore,
                           boolean excludedByCooldown) {
        this.meal = meal;
        this.ordering = ordering;
        this.orderingHash = orderingHash;
        this.generatingLabels = generatingLabels;
        this.d = d;
        this.m = m;
        this.phi = phi;
        this.predMean = predMean;
        this.bonus = bonus;
        this.ucbScore = ucbScore;
        this.excludedByCooldown = excludedByCooldown;
    }

    @PrePersist
    void onCreate() { createdAt = OffsetDateTime.now(); }

    public UUID getId() { return id; }
    public MealPeriod getMeal() { return meal; }
    public List<String> getOrdering() { return ordering; }
    public String getOrderingHash() { return orderingHash; }
    public List<String> getGeneratingLabels() { return generatingLabels; }
    public double getD() { return d; }
    public double getM() { return m; }
    public List<Double> getPhi() { return phi; }
    public Double getPredMean() { return predMean; }
    public Double getBonus() { return bonus; }
    public Double getUcbScore() { return ucbScore; }
    public boolean isExcludedByCooldown() { return excludedByCooldown; }
    public boolean isSuperseded() { return superseded; }
}
'@

W "$main\workflow\Recommendation.java" @'
package com.sustainabledining.workflow;

import com.sustainabledining.config.ExperimentConfig;
import com.sustainabledining.meal.MealPeriod;
import jakarta.persistence.*;
import java.time.OffsetDateTime;
import java.util.UUID;

@Entity
@Table(name = "recommendation")
public class Recommendation {
    @Id
    @GeneratedValue(strategy = GenerationType.UUID)
    private UUID id;

    @ManyToOne(fetch = FetchType.LAZY, optional = false)
    @JoinColumn(name = "meal_id", nullable = false)
    private MealPeriod meal;

    @ManyToOne(fetch = FetchType.LAZY, optional = false)
    @JoinColumn(name = "candidate_id", nullable = false)
    private CandidateLayout candidate;

    @Column(nullable = false, length = 10)
    private String source;

    @Column(name = "reason_code", nullable = false, length = 40)
    private String reasonCode;

    @ManyToOne(fetch = FetchType.LAZY, optional = false)
    @JoinColumn(name = "config_id", nullable = false)
    private ExperimentConfig config;

    @Column(name = "reference_model_id")
    private UUID referenceModelId;

    @Column(name = "learner_log_length", nullable = false)
    private int learnerLogLength;

    @Column(nullable = false)
    private boolean superseded;

    @Column(name = "created_at", nullable = false, updatable = false)
    private OffsetDateTime createdAt;

    protected Recommendation() {}

    public Recommendation(MealPeriod meal, CandidateLayout candidate, String source, String reasonCode,
                          ExperimentConfig config, UUID referenceModelId, int learnerLogLength) {
        this.meal = meal;
        this.candidate = candidate;
        this.source = source;
        this.reasonCode = reasonCode;
        this.config = config;
        this.referenceModelId = referenceModelId;
        this.learnerLogLength = learnerLogLength;
    }

    @PrePersist
    void onCreate() { createdAt = OffsetDateTime.now(); }

    public UUID getId() { return id; }
    public MealPeriod getMeal() { return meal; }
    public CandidateLayout getCandidate() { return candidate; }
    public String getSource() { return source; }
    public String getReasonCode() { return reasonCode; }
    public int getLearnerLogLength() { return learnerLogLength; }
}
'@

W "$main\workflow\Deployment.java" @'
package com.sustainabledining.workflow;

import com.sustainabledining.meal.MealPeriod;
import jakarta.persistence.*;
import java.time.OffsetDateTime;
import java.util.UUID;

/** What was ACTUALLY put on the serving line. The learner trains on this, never on the recommendation. */
@Entity
@Table(name = "deployment")
public class Deployment {
    @Id
    @GeneratedValue(strategy = GenerationType.UUID)
    private UUID id;

    @ManyToOne(fetch = FetchType.LAZY, optional = false)
    @JoinColumn(name = "meal_id", nullable = false)
    private MealPeriod meal;

    @ManyToOne(fetch = FetchType.LAZY, optional = false)
    @JoinColumn(name = "recommendation_id", nullable = false)
    private Recommendation recommendation;

    @ManyToOne(fetch = FetchType.LAZY, optional = false)
    @JoinColumn(name = "candidate_id", nullable = false)
    private CandidateLayout candidate;

    @Column(name = "deployed_by", nullable = false, length = 100)
    private String deployedBy;

    @Column(name = "override_reason")
    private String overrideReason;

    @Column(nullable = false)
    private boolean superseded;

    @Column(name = "created_at", nullable = false, updatable = false)
    private OffsetDateTime createdAt;

    protected Deployment() {}

    public Deployment(MealPeriod meal, Recommendation recommendation, CandidateLayout candidate, String deployedBy,
                      String overrideReason) {
        this.meal = meal;
        this.recommendation = recommendation;
        this.candidate = candidate;
        this.deployedBy = deployedBy;
        this.overrideReason = overrideReason;
    }

    @PrePersist
    void onCreate() { createdAt = OffsetDateTime.now(); }

    public boolean isOverride() { return !candidate.getId().equals(recommendation.getCandidate().getId()); }

    public UUID getId() { return id; }
    public MealPeriod getMeal() { return meal; }
    public Recommendation getRecommendation() { return recommendation; }
    public CandidateLayout getCandidate() { return candidate; }
    public String getDeployedBy() { return deployedBy; }
    public String getOverrideReason() { return overrideReason; }
}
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
    public List<ItemOutcome> getItems() { return items; }
}
'@

W "$main\workflow\ItemOutcome.java" @'
package com.sustainabledining.workflow;

import com.sustainabledining.meal.MenuItem;
import jakarta.persistence.*;
import java.math.BigDecimal;
import java.util.UUID;

@Entity
@Table(name = "item_outcome")
public class ItemOutcome {
    @Id
    @GeneratedValue(strategy = GenerationType.UUID)
    private UUID id;

    @ManyToOne(fetch = FetchType.LAZY, optional = false)
    @JoinColumn(name = "observation_id", nullable = false)
    private Observation observation;

    @ManyToOne(fetch = FetchType.LAZY, optional = false)
    @JoinColumn(name = "menu_item_id", nullable = false)
    private MenuItem menuItem;

    @Column(name = "portions_taken", nullable = false)
    private int portionsTaken;

    @Column(name = "waste_g", precision = 10, scale = 2)
    private BigDecimal wasteG;

    protected ItemOutcome() {}

    public ItemOutcome(Observation observation, MenuItem menuItem, int portionsTaken, BigDecimal wasteG) {
        this.observation = observation;
        this.menuItem = menuItem;
        this.portionsTaken = portionsTaken;
        this.wasteG = wasteG;
    }

    public UUID getId() { return id; }
    public MenuItem getMenuItem() { return menuItem; }
    public int getPortionsTaken() { return portionsTaken; }
    public BigDecimal getWasteG() { return wasteG; }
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

    public UUID getId() { return id; }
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

    public UUID getId() { return id; }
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

W "$main\workflow\Cooldown.java" @'
package com.sustainabledining.workflow;

import com.sustainabledining.meal.MealType;
import com.sustainabledining.semester.Semester;
import jakarta.persistence.*;
import java.util.UUID;

/** A non-neutral policy that is blocked for the next N occurrences of one meal type. P0 is never cooled down. */
@Entity
@Table(name = "cooldown")
public class Cooldown {
    @Id
    @GeneratedValue(strategy = GenerationType.UUID)
    private UUID id;

    @ManyToOne(fetch = FetchType.LAZY, optional = false)
    @JoinColumn(name = "semester_id", nullable = false)
    private Semester semester;

    @Column(name = "policy_label", nullable = false, length = 2)
    private String policyLabel;

    @Enumerated(EnumType.STRING)
    @Column(name = "meal_type", nullable = false, length = 10)
    private MealType mealType;

    @Column(name = "remaining_occurrences", nullable = false)
    private int remainingOccurrences;

    @ManyToOne(fetch = FetchType.LAZY)
    @JoinColumn(name = "source_event_id")
    private SafetyEvent sourceEvent;

    protected Cooldown() {}

    public Cooldown(Semester semester, String policyLabel, MealType mealType) {
        this.semester = semester;
        this.policyLabel = policyLabel;
        this.mealType = mealType;
    }

    public void decrement() {
        if (remainingOccurrences > 0) remainingOccurrences--;
    }

    public void reset(int occurrences, SafetyEvent source) {
        this.remainingOccurrences = occurrences;
        this.sourceEvent = source;
    }

    public UUID getId() { return id; }
    public String getPolicyLabel() { return policyLabel; }
    public MealType getMealType() { return mealType; }
    public int getRemainingOccurrences() { return remainingOccurrences; }
}
'@

W "$main\workflow\ForecastRecord.java" @'
package com.sustainabledining.workflow;

import com.sustainabledining.meal.MealPeriod;
import com.sustainabledining.meal.MenuItem;
import jakarta.persistence.*;
import java.time.OffsetDateTime;
import java.util.UUID;

/** Neutral-placement demand forecast for one menu item (planning output and context feature 8). */
@Entity
@Table(name = "forecast")
public class ForecastRecord {
    @Id
    @GeneratedValue(strategy = GenerationType.UUID)
    private UUID id;

    @ManyToOne(fetch = FetchType.LAZY, optional = false)
    @JoinColumn(name = "meal_id", nullable = false)
    private MealPeriod meal;

    @ManyToOne(fetch = FetchType.LAZY, optional = false)
    @JoinColumn(name = "menu_item_id", nullable = false)
    private MenuItem menuItem;

    @Column(name = "predicted_per_100", nullable = false)
    private double predictedPer100;

    @Column(name = "model_version", nullable = false, length = 40)
    private String modelVersion;

    @Column(name = "created_at", nullable = false, updatable = false)
    private OffsetDateTime createdAt;

    protected ForecastRecord() {}

    public ForecastRecord(MealPeriod meal, MenuItem menuItem, double predictedPer100, String modelVersion) {
        this.meal = meal;
        this.menuItem = menuItem;
        this.predictedPer100 = predictedPer100;
        this.modelVersion = modelVersion;
    }

    @PrePersist
    void onCreate() { createdAt = OffsetDateTime.now(); }

    public UUID getId() { return id; }
    public double getPredictedPer100() { return predictedPer100; }
}
'@

# ======================= repositories =======================
W "$main\workflow\WorkflowRepositories.java" @'
package com.sustainabledining.workflow;

/** Marker: the workflow repositories live in their own files in this package. */
final class WorkflowRepositories {
    private WorkflowRepositories() {}
}
'@

W "$main\workflow\ReferenceModelRepository.java" @'
package com.sustainabledining.workflow;

import java.util.Optional;
import java.util.UUID;
import org.springframework.data.jpa.repository.JpaRepository;

public interface ReferenceModelRepository extends JpaRepository<ReferenceModelEntity, UUID> {
    Optional<ReferenceModelEntity> findBySemesterId(UUID semesterId);
}
'@

W "$main\workflow\CandidateLayoutRepository.java" @'
package com.sustainabledining.workflow;

import java.util.List;
import java.util.UUID;
import org.springframework.data.jpa.repository.JpaRepository;

public interface CandidateLayoutRepository extends JpaRepository<CandidateLayout, UUID> {
    List<CandidateLayout> findByMealIdAndSupersededFalse(UUID mealId);
}
'@

W "$main\workflow\RecommendationRepository.java" @'
package com.sustainabledining.workflow;

import java.util.Optional;
import java.util.UUID;
import org.springframework.data.jpa.repository.JpaRepository;

public interface RecommendationRepository extends JpaRepository<Recommendation, UUID> {
    Optional<Recommendation> findByMealIdAndSupersededFalse(UUID mealId);
}
'@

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

    /** Most recent first: deployments of meals before `idx` (used for recent nudge exposure). */
    @Query("select d from Deployment d where d.meal.semester.id = :sid and d.superseded = false "
            + "and d.meal.mealIndex < :idx order by d.meal.mealIndex desc")
    List<Deployment> findEarlier(@Param("sid") UUID semesterId, @Param("idx") int mealIndex, Pageable page);
}
'@

W "$main\workflow\ObservationRepository.java" @'
package com.sustainabledining.workflow;

import java.util.Optional;
import java.util.UUID;
import org.springframework.data.jpa.repository.JpaRepository;

public interface ObservationRepository extends JpaRepository<Observation, UUID> {
    Optional<Observation> findFirstByMealIdOrderByRevisionDesc(UUID mealId);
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

W "$main\workflow\SafetyEventRepository.java" @'
package com.sustainabledining.workflow;

import java.util.List;
import java.util.UUID;
import org.springframework.data.jpa.repository.JpaRepository;

public interface SafetyEventRepository extends JpaRepository<SafetyEvent, UUID> {
    List<SafetyEvent> findByMealSemesterIdAndSupersededFalseOrderByCreatedAtAsc(UUID semesterId);
    List<SafetyEvent> findByMealSemesterIdAndSupersededFalseAndAcknowledgedAtIsNullOrderByCreatedAtAsc(UUID semesterId);
    List<SafetyEvent> findByMealIdAndSupersededFalse(UUID mealId);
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
    List<Cooldown> findBySemesterIdAndRemainingOccurrencesGreaterThan(UUID semesterId, int remaining);
    List<Cooldown> findBySemesterIdAndMealTypeAndRemainingOccurrencesGreaterThan(UUID semesterId, MealType mealType,
                                                                                 int remaining);
    Optional<Cooldown> findBySemesterIdAndPolicyLabelAndMealType(UUID semesterId, String policyLabel, MealType mealType);
}
'@

W "$main\workflow\ForecastRecordRepository.java" @'
package com.sustainabledining.workflow;

import java.util.List;
import java.util.UUID;
import org.springframework.data.jpa.repository.JpaRepository;

public interface ForecastRecordRepository extends JpaRepository<ForecastRecord, UUID> {
    List<ForecastRecord> findByMealId(UUID mealId);
}
'@

# ======================= payload building =======================
W "$main\workflow\Payloads.java" @'
package com.sustainabledining.workflow;

import com.sustainabledining.meal.MealPeriod;
import com.sustainabledining.meal.MenuItem;
import com.sustainabledining.semester.ServingSlot;
import java.util.*;

/** Builds the snake_case JSON payloads of contracts/schemas from database entities. */
public final class Payloads {
    private Payloads() {}

    public static Map<String, Object> meal(MealPeriod m) {
        Map<String, Object> out = new LinkedHashMap<>();
        out.put("id", m.getId().toString());
        out.put("meal_type", m.getMealType().name());
        out.put("date", m.getMealDate().toString());
        out.put("expected_attendance", m.getExpectedAttendance());
        out.put("enrolled", m.getSemester().getEnrolledStudents());
        return out;
    }

    public static List<Map<String, Object>> menuItems(MealPeriod m) {
        List<Map<String, Object>> out = new ArrayList<>();
        m.getMenuItems().stream().sorted(Comparator.comparingInt(MenuItem::getStandardSlot)).forEach(i -> {
            Map<String, Object> item = new LinkedHashMap<>();
            item.put("id", i.getId().toString());
            item.put("dish_id", i.getDish().getId().toString());
            item.put("category", i.getDish().getCategory());
            item.put("role", i.getRole().name());
            item.put("standard_slot", i.getStandardSlot());
            item.put("carbon_score", i.getCarbonScore().doubleValue());
            item.put("carbon_factor_snapshot", i.getCarbonFactorSnapshot().doubleValue());
            item.put("portion_mass_snapshot", i.getPortionMassSnapshot().doubleValue());
            out.add(item);
        });
        return out;
    }

    public static List<Map<String, Object>> slots(List<ServingSlot> slots) {
        List<Map<String, Object>> out = new ArrayList<>();
        for (ServingSlot s : slots) {
            Map<String, Object> slot = new LinkedHashMap<>();
            slot.put("slot_index", s.getSlotIndex());
            slot.put("visibility", s.getVisibility().doubleValue());
            slot.put("eligible_slot", s.isEligibleSlot());
            out.add(slot);
        }
        return out;
    }

    public static Map<String, Object> observation(Observation o) {
        List<Map<String, Object>> items = new ArrayList<>();
        for (ItemOutcome it : o.getItems()) {
            Map<String, Object> item = new LinkedHashMap<>();
            item.put("menu_item_id", it.getMenuItem().getId().toString());
            item.put("portions_taken", it.getPortionsTaken());
            item.put("waste_g", it.getWasteG() == null ? null : it.getWasteG().doubleValue());
            items.add(item);
        }
        Map<String, Object> out = new LinkedHashMap<>();
        out.put("actual_attendance", o.getActualAttendance());
        out.put("aggregate_waste_g", o.getAggregateWasteG().doubleValue());
        out.put("item_outcomes", items);
        return out;
    }

    public static double dbl(Object v) {
        return ((Number) v).doubleValue();
    }

    public static Double dblOrNull(Object v) {
        return v == null ? null : ((Number) v).doubleValue();
    }

    public static List<String> strings(Object v) {
        List<String> out = new ArrayList<>();
        for (Object o : (List<?>) v) out.add(String.valueOf(o));
        return out;
    }

    public static List<Double> doubles(Object v) {
        List<Double> out = new ArrayList<>();
        for (Object o : (List<?>) v) out.add(((Number) o).doubleValue());
        return out;
    }
}
'@

W "$main\workflow\CatalogueContext.java" @'
package com.sustainabledining.workflow;

import com.sustainabledining.catalog.CarbonScorer;
import com.sustainabledining.integration.SimGateway;
import com.sustainabledining.semester.Semester;
import com.sustainabledining.semester.SemesterMode;
import java.util.Map;
import java.util.UUID;
import java.util.concurrent.ConcurrentHashMap;
import org.springframework.stereotype.Component;

/** Catalogue-wide median carbon score. Demo semesters use the simulator's catalogue so results match the harness. */
@Component
public class CatalogueContext {
    private final CarbonScorer scorer;
    private final SimGateway sim;
    private final Map<UUID, Double> demoMedians = new ConcurrentHashMap<>();

    public CatalogueContext(CarbonScorer scorer, SimGateway sim) {
        this.scorer = scorer;
        this.sim = sim;
    }

    public double median(Semester semester) {
        if (semester.getMode() == SemesterMode.SIMULATED_DEMO) {
            return demoMedians.computeIfAbsent(semester.getId(), id -> ((Number) sim
                    .mealSpec(semester.getSimSeed(), semester.getSimScenario(), 0)
                    .get("catalogue_median_carbon_score")).doubleValue());
        }
        return scorer.median().doubleValue();
    }
}
'@

# ======================= DTOs =======================
W "$main\workflow\WorkflowDtos.java" @'
package com.sustainabledining.workflow;

import com.sustainabledining.meal.EvalStatus;
import com.sustainabledining.meal.MealState;
import jakarta.validation.Valid;
import jakarta.validation.constraints.*;
import java.math.BigDecimal;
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
}
'@

# ======================= workflow service =======================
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
        Observation obs = new Observation(meal, 1, request.actualAttendance(), request.aggregateWasteG(), source,
                request.enteredBy().trim());
        for (ObservedItem item : request.items()) {
            obs.addItem(menu.get(item.menuItemId()), item.portionsTaken(), item.wasteG());
        }
        observations.save(obs);
        meal.transitionTo(MealState.OBSERVED);
    }

    // ------------------------------------------------------------------ evaluate
    @SuppressWarnings("unchecked")
    public EvaluationView evaluate(UUID mealId) {
        MealPeriod meal = mealService.load(mealId);
        if (meal.getState() != MealState.OBSERVED) {
            throw ApiException.conflict("NOT_EVALUABLE",
                    "meal " + meal.getMealIndex() + " is " + meal.getState() + "; only OBSERVED meals can be evaluated");
        }
        Semester semester = meal.getSemester();
        ConfigView cfg = new ConfigView(semester.getConfig().getBody());
        Deployment dep = deployments.findByMealIdAndSupersededFalse(mealId).orElseThrow();
        Observation obs = observations.findFirstByMealIdOrderByRevisionDesc(mealId).orElseThrow();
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
        String status = String.valueOf(resp.get("eval_status"));
        boolean learnerUpdate = Boolean.TRUE.equals(resp.get("learner_update"));
        MealMetrics mm = metrics.save(new MealMetrics(meal, obs, (Map<String, Object>) resp.get("metrics"),
                learnerUpdate, reference.map(ReferenceModelEntity::getId).orElse(null), semester.getConfig()));
        meal.setEvalStatus(EvalStatus.valueOf(status));

        List<SafetyEvent> saved = new ArrayList<>();
        for (Object o : (List<?>) resp.get("safety_events")) {
            Map<?, ?> e = (Map<?, ?>) o;
            saved.add(events.save(new SafetyEvent(meal, String.valueOf(e.get("rule")), Payloads.dbl(e.get("observed_value")),
                    Payloads.dbl(e.get("threshold")), String.valueOf(e.get("action")),
                    Payloads.strings(e.get("cooldown_labels")))));
        }

        // Safety bookkeeping, in the same order as the harness.
        if (!"EXCLUDED_ZERO_ATTENDANCE".equals(status)) {
            for (Cooldown c : cooldowns.findBySemesterIdAndMealTypeAndRemainingOccurrencesGreaterThan(
                    semester.getId(), meal.getMealType(), 0)) {
                c.decrement();
            }
            int occurrences = cfg.getInt("safety.cooldown_occurrences");
            for (SafetyEvent e : saved) {
                for (String label : e.getCooldownLabels()) {
                    Cooldown c = cooldowns.findBySemesterIdAndPolicyLabelAndMealType(semester.getId(), label,
                            meal.getMealType()).orElseGet(() -> new Cooldown(semester, label, meal.getMealType()));
                    c.reset(occurrences, e);
                    cooldowns.save(c);
                }
            }
            if (Boolean.TRUE.equals(resp.get("force_p0_next"))) {
                nextSameType(meal).ifPresent(n -> n.setForceP0(true));
            }
        } else if (meal.isForceP0()) {
            nextSameType(meal).ifPresent(n -> n.setForceP0(true));   // a skipped meal does not consume the rollback
        }
        meal.transitionTo(MealState.EVALUATED);

        boolean fitted = reference.isPresent();
        if (meal.getPhase() == Phase.BASELINE && isLastBaselineMeal(meal)) {
            try {
                doFitReference(semester);
                fitted = true;
            } catch (ApiException e) {
                log.warn("Reference fit after the baseline failed ({}); retry with POST /api/semesters/{}/reference/fit",
                        e.getMessage(), semester.getId());
            }
        }
        return evaluationView(meal, dep, mm, saved, fitted);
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

W "$main\workflow\WorkflowController.java" @'
package com.sustainabledining.workflow;

import com.sustainabledining.workflow.WorkflowDtos.*;
import jakarta.validation.Valid;
import java.util.List;
import java.util.UUID;
import org.springframework.web.bind.annotation.*;

@RestController
public class WorkflowController {
    private final WorkflowService workflow;

    public WorkflowController(WorkflowService workflow) {
        this.workflow = workflow;
    }

    /** PLANNED -> RECOMMENDED: asks the ML service for the candidate layouts and its choice. */
    @PostMapping("/api/meals/{id}/recommend")
    public RecommendationView recommend(@PathVariable UUID id) {
        return workflow.recommend(id);
    }

    @GetMapping("/api/meals/{id}/recommendation")
    public RecommendationView recommendation(@PathVariable UUID id) {
        return workflow.getRecommendation(id);
    }

    /** RECOMMENDED -> DEPLOYED: accept (no candidateId) or override (candidateId + overrideReason). */
    @PostMapping("/api/meals/{id}/deploy")
    public DeploymentView deploy(@PathVariable UUID id, @Valid @RequestBody DeployRequest request) {
        return workflow.deploy(id, request);
    }

    /** DEPLOYED -> OBSERVED -> EVALUATED. If evaluation fails (ML service down), retry with /evaluate. */
    @PostMapping("/api/meals/{id}/observation")
    public EvaluationView observe(@PathVariable UUID id, @Valid @RequestBody ObservationRequest request) {
        workflow.observe(id, request, "MANUAL");
        return workflow.evaluate(id);
    }

    @PostMapping("/api/meals/{id}/evaluate")
    public EvaluationView evaluate(@PathVariable UUID id) {
        return workflow.evaluate(id);
    }

    @PostMapping("/api/semesters/{id}/reference/fit")
    public ReferenceView fitReference(@PathVariable UUID id) {
        return workflow.fitReference(id);
    }

    @GetMapping("/api/semesters/{id}/safety-events")
    public List<SafetyEventView> safetyEvents(@PathVariable UUID id,
                                              @RequestParam(defaultValue = "false") boolean unacknowledged) {
        return workflow.safetyEvents(id, unacknowledged);
    }

    @PostMapping("/api/safety-events/{id}/acknowledge")
    public SafetyEventView acknowledge(@PathVariable UUID id, @Valid @RequestBody AcknowledgeRequest request) {
        return workflow.acknowledge(id, request.by());
    }
}
'@

# ======================= demo runner =======================
W "$main\demo\DemoService.java" @'
package com.sustainabledining.demo;

import com.sustainabledining.common.ApiException;
import com.sustainabledining.integration.SimGateway;
import com.sustainabledining.integration.SimOutOfOrderException;
import com.sustainabledining.meal.MealDtos.MealDetail;
import com.sustainabledining.meal.MealDtos.MenuItemResponse;
import com.sustainabledining.meal.MealPeriod;
import com.sustainabledining.meal.MealPeriodRepository;
import com.sustainabledining.meal.MealService;
import com.sustainabledining.meal.MealState;
import com.sustainabledining.semester.Semester;
import com.sustainabledining.semester.SemesterMode;
import com.sustainabledining.semester.SemesterService;
import com.sustainabledining.workflow.WorkflowDtos.*;
import com.sustainabledining.workflow.WorkflowService;
import java.math.BigDecimal;
import java.util.*;
import org.springframework.stereotype.Service;

/**
 * Drives a SIMULATED_DEMO semester: the simulator plays the mess (menus and outcomes), the real workflow does
 * everything else. Not transactional itself: each workflow step commits on its own, like a real manager's clicks.
 */
@Service
public class DemoService {
    private final SemesterService semesters;
    private final MealPeriodRepository meals;
    private final MealService mealService;
    private final WorkflowService workflow;
    private final SimGateway sim;

    public DemoService(SemesterService semesters, MealPeriodRepository meals, MealService mealService,
                       WorkflowService workflow, SimGateway sim) {
        this.semesters = semesters;
        this.meals = meals;
        this.mealService = mealService;
        this.workflow = workflow;
        this.sim = sim;
    }

    public List<EvaluationView> run(UUID semesterId, int count) {
        List<EvaluationView> out = new ArrayList<>();
        for (int i = 0; i < count; i++) {
            EvaluationView v = runNext(semesterId);
            if (v == null) break;
            out.add(v);
        }
        return out;
    }

    /** Runs the next unfinished meal to EVALUATED, resuming from whatever state it is in. Null when complete. */
    @SuppressWarnings("unchecked")
    public EvaluationView runNext(UUID semesterId) {
        Semester s = semesters.load(semesterId);
        if (s.getMode() != SemesterMode.SIMULATED_DEMO) {
            throw ApiException.conflict("NOT_A_DEMO", "only SIMULATED_DEMO semesters can be run by the simulator");
        }
        Optional<MealPeriod> next = meals.findFirstBySemesterIdAndStateNotOrderByMealIndexAsc(semesterId, MealState.EVALUATED);
        if (next.isEmpty()) {
            return null;
        }
        UUID mealId = next.get().getId();
        int t = next.get().getMealIndex();
        MealState state = next.get().getState();
        Map<String, Object> spec = sim.mealSpec(s.getSimSeed(), s.getSimScenario(), t);
        Map<String, Object> simMeal = (Map<String, Object>) spec.get("meal");
        if (((Number) simMeal.get("enrolled")).intValue() != s.getEnrolledStudents()
                || !String.valueOf(simMeal.get("date")).equals(next.get().getMealDate().toString())) {
            throw ApiException.unprocessable("DEMO_MISMATCH", "a demo semester must match the simulator: start on "
                    + simMeal.get("date") + " (for meal " + t + ") with " + simMeal.get("enrolled") + " enrolled students");
        }

        if (state == MealState.PLANNED) {
            if (t == 0) {
                sim.reset(s.getSimSeed(), s.getSimScenario());
            }
            mealService.planFromSimulator(mealId, spec);
            workflow.recommend(mealId);
            state = MealState.RECOMMENDED;
        }
        if (state == MealState.RECOMMENDED) {
            workflow.deploy(mealId, new DeployRequest(null, "demo-simulator", null));
            state = MealState.DEPLOYED;
        }
        if (state == MealState.DEPLOYED) {
            observeFromSimulator(s, mealId, t, spec);
        }
        return workflow.evaluate(mealId);
    }

    @SuppressWarnings("unchecked")
    private void observeFromSimulator(Semester s, UUID mealId, int t, Map<String, Object> spec) {
        Map<String, String> javaToSim = idMap(mealService.get(mealId), spec);
        Map<String, String> simToJava = new HashMap<>();
        javaToSim.forEach((j, si) -> simToJava.put(si, j));
        Map<String, Object> request = outcomeRequest(s, t, spec, javaToSim, workflow.deployedOrdering(mealId));
        Map<String, Object> obs;
        try {
            obs = sim.outcome(request);
        } catch (SimOutOfOrderException e) {
            resync(s, t);   // simulator was restarted or used by another semester: replay earlier meals
            obs = sim.outcome(request);
        }
        List<ObservedItem> items = new ArrayList<>();
        for (Object o : (List<Object>) obs.get("item_outcomes")) {
            Map<String, Object> it = (Map<String, Object>) o;
            items.add(new ObservedItem(UUID.fromString(simToJava.get(String.valueOf(it.get("menu_item_id")))),
                    ((Number) it.get("portions_taken")).intValue(), null));
        }
        workflow.observe(mealId, new ObservationRequest(((Number) obs.get("actual_attendance")).intValue(),
                new BigDecimal(String.valueOf(obs.get("aggregate_waste_g"))), items, "demo-simulator"), "SIMULATED");
    }

    /** Replays meals 0..t-1 into a fresh simulator using the layouts that were actually deployed. */
    private void resync(Semester s, int t) {
        sim.reset(s.getSimSeed(), s.getSimScenario());
        for (int k = 0; k < t; k++) {
            MealPeriod m = meals.findBySemesterIdAndMealIndex(s.getId(), k).orElseThrow();
            Map<String, Object> spec = sim.mealSpec(s.getSimSeed(), s.getSimScenario(), k);
            sim.outcome(outcomeRequest(s, k, spec, idMap(mealService.get(m.getId()), spec),
                    workflow.deployedOrdering(m.getId())));
        }
    }

    private static Map<String, Object> outcomeRequest(Semester s, int t, Map<String, Object> spec,
                                                      Map<String, String> javaToSim, List<String> javaOrdering) {
        Map<String, Object> req = new LinkedHashMap<>();
        req.put("seed", s.getSimSeed());
        req.put("scenario", s.getSimScenario());
        req.put("meal_index", t);
        req.put("meal", spec.get("meal"));
        req.put("menu_items", spec.get("menu_items"));
        req.put("deployed_ordering", javaOrdering.stream().map(javaToSim::get).toList());
        return req;
    }

    /** Java menu-item id -> simulator menu-item id, matched by dish name. */
    @SuppressWarnings("unchecked")
    private static Map<String, String> idMap(MealDetail detail, Map<String, Object> spec) {
        Map<String, Object> names = (Map<String, Object>) spec.get("dish_names");
        Map<String, String> simItemByName = new HashMap<>();
        for (Object o : (List<Object>) spec.get("menu_items")) {
            Map<String, Object> it = (Map<String, Object>) o;
            String name = String.valueOf(names.get(String.valueOf(it.get("dish_id"))));
            simItemByName.put(name.toLowerCase(Locale.ROOT), String.valueOf(it.get("id")));
        }
        Map<String, String> out = new HashMap<>();
        for (MenuItemResponse item : detail.items()) {
            String simId = simItemByName.get(item.dishName().toLowerCase(Locale.ROOT));
            if (simId == null) {
                throw ApiException.unprocessable("DEMO_MISMATCH", "menu item " + item.dishName() + " is not on the simulator's menu");
            }
            out.put(item.id().toString(), simId);
        }
        return out;
    }
}
'@

W "$main\demo\DemoController.java" @'
package com.sustainabledining.demo;

import com.sustainabledining.workflow.WorkflowDtos.EvaluationView;
import java.util.List;
import java.util.UUID;
import org.springframework.web.bind.annotation.*;

@RestController
public class DemoController {
    private final DemoService demo;

    public DemoController(DemoService demo) {
        this.demo = demo;
    }

    /** Runs the next `meals` meals of a SIMULATED_DEMO semester end to end (default 1). */
    @PostMapping("/api/semesters/{id}/demo/run")
    public List<EvaluationView> run(@PathVariable UUID id, @RequestParam(defaultValue = "1") int meals) {
        return demo.run(id, Math.max(1, Math.min(meals, 336)));
    }
}
'@

# ======================= tests =======================
W "$test\workflow\FakeMlGateway.java" @'
package com.sustainabledining.workflow;

import com.sustainabledining.integration.MlGateway;
import java.util.*;

/** Stand-in for the Python ML service so the Java workflow can be tested on its own. */
public class FakeMlGateway implements MlGateway {
    public Map<String, Object> lastRecommend;
    public Map<String, Object> lastEvaluate;
    public int fitCalls;
    public List<Map<String, Object>> nextEvents = new ArrayList<>();

    public void reset() {
        lastRecommend = null;
        lastEvaluate = null;
        fitCalls = 0;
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

    @Override
    public Map<String, Object> evaluate(Map<String, Object> req) {
        lastEvaluate = req;
        boolean hasRef = req.get("reference_model") != null;
        Map<String, Object> m = new HashMap<>();
        m.put("carbon_per_attendee", 1.2);
        m.put("waste_g_per_attendee", 30.0);
        m.put("log_waste", 3.43);
        m.put("eligible_uptake", 0.99);
        m.put("total_portions_per_attendee", 3.5);
        m.put("c_ref", hasRef ? 1.25 : null);
        m.put("w_ref", hasRef ? 30.0 : null);
        m.put("uptake_ref", hasRef ? 0.99 : null);
        m.put("z_c", hasRef ? 0.04 : null);
        m.put("z_w", hasRef ? 0.0 : null);
        m.put("reward_unclipped", hasRef ? 0.04 : null);
        m.put("reward", hasRef ? 0.04 : null);
        List<Map<String, Object>> fired = nextEvents;
        nextEvents = new ArrayList<>();
        Map<String, Object> resp = new HashMap<>();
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

W "$test\workflow\WorkflowTest.java" @'
package com.sustainabledining.workflow;

import static org.assertj.core.api.Assertions.assertThat;
import static org.springframework.test.web.servlet.request.MockMvcRequestBuilders.*;
import static org.springframework.test.web.servlet.result.MockMvcResultMatchers.*;

import com.fasterxml.jackson.databind.JsonNode;
import com.fasterxml.jackson.databind.ObjectMapper;
import com.sustainabledining.catalog.Dish;
import com.sustainabledining.catalog.DishRepository;
import com.sustainabledining.integration.MlGateway;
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
import org.springframework.boot.test.context.TestConfiguration;
import org.springframework.context.annotation.Bean;
import org.springframework.context.annotation.Import;
import org.springframework.context.annotation.Primary;
import org.springframework.http.MediaType;
import org.springframework.test.context.ActiveProfiles;
import org.springframework.test.web.servlet.MockMvc;
import org.springframework.transaction.annotation.Transactional;

@SpringBootTest
@AutoConfigureMockMvc
@ActiveProfiles("test")
@Transactional
@Import(WorkflowTest.FakeConfig.class)
class WorkflowTest {

    @TestConfiguration
    static class FakeConfig {
        @Bean
        @Primary
        FakeMlGateway fakeMlGateway() {
            return new FakeMlGateway();
        }
    }

    @Autowired MockMvc mvc;
    @Autowired ObjectMapper mapper;
    @Autowired FakeMlGateway fake;
    @Autowired DishRepository dishes;
    @Autowired SemesterService semesters;
    @Autowired MealPeriodRepository meals;
    @Autowired MealService mealService;
    @Autowired WorkflowService workflow;
    @Autowired CooldownRepository cooldowns;
    @Autowired DeploymentRepository deployments;
    @Autowired MlGateway gateway;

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
        semesterId = semesters.create(new CreateSemesterRequest("Test", SemesterMode.LIVE, LocalDate.of(2026, 7, 6),
                1000, null, null, null, null, null)).id();
    }

    private UUID mealId(int index) {
        return meals.findBySemesterIdAndMealIndex(semesterId, index).orElseThrow().getId();
    }

    private ObservationRequest observation(UUID mealId) {
        List<ObservedItem> items = mealService.get(mealId).items().stream()
                .map(i -> new ObservedItem(i.id(), 200, null)).toList();
        return new ObservationRequest(800, new BigDecimal("24000"), items, "tester");
    }

    private EvaluationView runMeal(int index) {
        UUID id = mealId(index);
        mealService.plan(id, new PlanRequest(820, menu));
        workflow.recommend(id);
        workflow.deploy(id, new DeployRequest(null, "tester", null));
        workflow.observe(id, observation(id), "MANUAL");
        return workflow.evaluate(id);
    }

    private String observationJson(UUID mealId) throws Exception {
        return mapper.writeValueAsString(observation(mealId));
    }

    @Test
    void theFakeGatewayIsTheOneInUse() {
        assertThat(gateway).isSameAs(fake);
    }

    @Test
    void aMealMovesThroughEveryStateOverHttp() throws Exception {
        UUID id = mealId(0);
        mealService.plan(id, new PlanRequest(820, menu));

        mvc.perform(post("/api/meals/" + id + "/recommend"))
                .andExpect(status().isOk())
                .andExpect(jsonPath("$.state").value("RECOMMENDED"))
                .andExpect(jsonPath("$.source").value("BASELINE"))
                .andExpect(jsonPath("$.candidates.length()").value(2))
                .andExpect(jsonPath("$.candidates[0].dishOrder[0]").value("Chicken Curry"));

        mvc.perform(post("/api/meals/" + id + "/deploy").contentType(MediaType.APPLICATION_JSON)
                        .content("{\"deployedBy\": \"manager\"}"))
                .andExpect(status().isOk())
                .andExpect(jsonPath("$.state").value("DEPLOYED"))
                .andExpect(jsonPath("$.override").value(false));

        mvc.perform(post("/api/meals/" + id + "/observation").contentType(MediaType.APPLICATION_JSON)
                        .content(observationJson(id)))
                .andExpect(status().isOk())
                .andExpect(jsonPath("$.state").value("EVALUATED"))
                .andExpect(jsonPath("$.evalStatus").value("OK"))
                .andExpect(jsonPath("$.learnerUpdate").value(false))
                .andExpect(jsonPath("$.reward").doesNotExist());

        mvc.perform(get("/api/meals/" + id)).andExpect(jsonPath("$.state").value("EVALUATED"));
    }

    @Test
    void anOverrideNeedsAReasonAndIsRecorded() throws Exception {
        UUID id = mealId(0);
        mealService.plan(id, new PlanRequest(820, menu));
        RecommendationView rec = workflow.recommend(id);
        UUID other = rec.candidates().stream().filter(c -> !c.recommended()).findFirst().orElseThrow().id();

        mvc.perform(post("/api/meals/" + id + "/deploy").contentType(MediaType.APPLICATION_JSON)
                        .content("{\"deployedBy\": \"manager\", \"candidateId\": \"" + other + "\"}"))
                .andExpect(status().isUnprocessableEntity())
                .andExpect(jsonPath("$.error").value("OVERRIDE_REASON_REQUIRED"));

        mvc.perform(post("/api/meals/" + id + "/deploy").contentType(MediaType.APPLICATION_JSON)
                        .content("{\"deployedBy\": \"manager\", \"candidateId\": \"" + other
                                + "\", \"overrideReason\": \"paneer ran out\"}"))
                .andExpect(status().isOk())
                .andExpect(jsonPath("$.override").value(true))
                .andExpect(jsonPath("$.candidateId").value(other.toString()));

        assertThat(deployments.findByMealIdAndSupersededFalse(id).orElseThrow().getCandidate().getId()).isEqualTo(other);
    }

    @Test
    void mealsMustRunInOrder() throws Exception {
        UUID second = mealId(1);
        mealService.plan(second, new PlanRequest(820, menu));
        mvc.perform(post("/api/meals/" + second + "/recommend"))
                .andExpect(status().isConflict())
                .andExpect(jsonPath("$.error").value("OUT_OF_ORDER"));
    }

    @Test
    void aRecommendationNeedsAMenu() throws Exception {
        mvc.perform(post("/api/meals/" + mealId(0) + "/recommend"))
                .andExpect(status().isUnprocessableEntity())
                .andExpect(jsonPath("$.error").value("MENU_REQUIRED"));
    }

    @Test
    void stepsCannotBeSkipped() throws Exception {
        UUID id = mealId(0);
        mealService.plan(id, new PlanRequest(820, menu));
        mvc.perform(post("/api/meals/" + id + "/deploy").contentType(MediaType.APPLICATION_JSON)
                        .content("{\"deployedBy\": \"manager\"}"))
                .andExpect(status().isConflict())
                .andExpect(jsonPath("$.error").value("NOT_DEPLOYABLE"));
    }

    @Test
    void theObservationMustCoverEveryMenuItem() throws Exception {
        UUID id = mealId(0);
        mealService.plan(id, new PlanRequest(820, menu));
        workflow.recommend(id);
        workflow.deploy(id, new DeployRequest(null, "tester", null));
        ObservationRequest full = observation(id);
        ObservationRequest partial = new ObservationRequest(800, new BigDecimal("24000"),
                full.items().subList(0, 3), "tester");
        mvc.perform(post("/api/meals/" + id + "/observation").contentType(MediaType.APPLICATION_JSON)
                        .content(mapper.writeValueAsString(partial)))
                .andExpect(status().isUnprocessableEntity())
                .andExpect(jsonPath("$.error").value("INVALID_OBSERVATION"));
    }

    @Test
    void aRollbackForcesP0AndCoolsDownOnlyThatMealType() {
        fake.nextEvents = List.of(FakeMlGateway.event("ROLLBACK", List.of("P2", "P3")));
        runMeal(0);                                                        // breakfast

        assertThat(meals.findById(mealId(3)).orElseThrow().isForceP0()).isTrue();   // next breakfast
        assertThat(meals.findById(mealId(1)).orElseThrow().isForceP0()).isFalse();  // lunch unaffected
        Cooldown p2 = cooldowns.findBySemesterIdAndPolicyLabelAndMealType(semesterId, "P2", MealType.BREAKFAST).orElseThrow();
        assertThat(p2.getRemainingOccurrences()).isEqualTo(3);

        runMeal(1);
        runMeal(2);                                                        // lunch and dinner do not count down
        assertThat(p2.getRemainingOccurrences()).isEqualTo(3);

        EvaluationView breakfast = runMeal(3);
        assertThat(fake.lastRecommend.get("force_p0")).isEqualTo(true);
        assertThat((List<?>) fake.lastRecommend.get("active_cooldowns")).hasSize(2);
        assertThat(breakfast.deployedLabels()).contains("P0");
        assertThat(p2.getRemainingOccurrences()).isEqualTo(2);
    }

    @Test
    @SuppressWarnings("unchecked")
    void theReferenceIsFittedWhenTheBaselineEndsAndTheLearnerSeesDeployedMeals() {
        for (int t = 0; t < 42; t++) {
            runMeal(t);
        }
        assertThat(fake.fitCalls).isEqualTo(1);
        assertThat(semesters.get(semesterId).referenceFitted()).isTrue();

        EvaluationView firstWarmup = runMeal(42);
        assertThat(fake.lastRecommend.get("phase")).isEqualTo("WARMUP");
        assertThat((List<?>) fake.lastRecommend.get("forecast")).isNotEmpty();
        assertThat(fake.lastRecommend.get("warmup_cursor")).isEqualTo(0);
        assertThat(fake.lastEvaluate.get("reference_model")).isNotNull();
        assertThat(firstWarmup.learnerUpdate()).isTrue();

        runMeal(43);
        runMeal(44);
        UUID next = mealId(45);
        mealService.plan(next, new PlanRequest(820, menu));
        workflow.recommend(next);
        List<Map<String, Object>> log = (List<Map<String, Object>>) fake.lastRecommend.get("learner_log");
        assertThat(log).hasSize(3);                                        // meals 42, 43, 44 (baseline never trains)
        assertThat(log.get(0).get("deployed_labels")).isEqualTo(List.of("P2", "P3"));
        assertThat((List<?>) fake.lastRecommend.get("exposure_history")).hasSize(9);
        assertThat(fake.lastRecommend.get("warmup_cursor")).isEqualTo(1);   // one earlier warm-up breakfast
        assertThat((List<?>) fake.lastEvaluate.get("same_type_history")).hasSize(2);
    }

    @Test
    void safetyEventsCanBeAcknowledged() throws Exception {
        fake.nextEvents = List.of(FakeMlGateway.event("ALERT_ONLY", List.of()));
        runMeal(0);
        String json = mvc.perform(get("/api/semesters/" + semesterId + "/safety-events").param("unacknowledged", "true"))
                .andExpect(status().isOk())
                .andExpect(jsonPath("$.length()").value(1))
                .andReturn().getResponse().getContentAsString();
        JsonNode first = mapper.readTree(json).get(0);
        mvc.perform(post("/api/safety-events/" + first.get("id").asText() + "/acknowledge")
                        .contentType(MediaType.APPLICATION_JSON).content("{\"by\": \"manager\"}"))
                .andExpect(status().isOk())
                .andExpect(jsonPath("$.acknowledgedBy").value("manager"));
        mvc.perform(get("/api/semesters/" + semesterId + "/safety-events").param("unacknowledged", "true"))
                .andExpect(jsonPath("$.length()").value(0));
    }

    @Test
    void theDemoRunnerRefusesLiveSemesters() throws Exception {
        mvc.perform(post("/api/semesters/" + semesterId + "/demo/run"))
                .andExpect(status().isConflict())
                .andExpect(jsonPath("$.error").value("NOT_A_DEMO"));
    }
}
'@

Write-Host ""
Write-Host "Done. Now apply the 3 small Python edits from the message, then run:  mvn test   (expect 39 tests)"
