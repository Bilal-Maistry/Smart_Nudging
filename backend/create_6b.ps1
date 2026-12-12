# create_6b.ps1 - M6b: semesters, serving slots, meal schedule, menus and the meal state machine.
# Put this file in C:\Games\sustainable-dining\backend and run:
#   powershell -ExecutionPolicy Bypass -File .\create_6b.ps1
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

# ======================= config helper =======================
W "$main\config\ConfigView.java" @'
package com.sustainabledining.config;

import java.util.List;
import java.util.Map;

/** Read-only, dotted-path access to an experiment config body, e.g. getInt("semester.weeks"). */
public final class ConfigView {
    private final Map<String, Object> body;

    public ConfigView(Map<String, Object> body) {
        this.body = body;
    }

    public Object get(String path) {
        Object node = body;
        for (String key : path.split("\\.")) {
            if (!(node instanceof Map<?, ?> map) || !map.containsKey(key)) {
                throw new IllegalArgumentException("config has no '" + path + "'");
            }
            node = map.get(key);
        }
        return node;
    }

    public int getInt(String path) { return ((Number) get(path)).intValue(); }

    public double getDouble(String path) { return ((Number) get(path)).doubleValue(); }

    public List<String> getStringList(String path) {
        return ((List<?>) get(path)).stream().map(String::valueOf).toList();
    }
}
'@

# ======================= catalogue: carbon score =======================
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
}
'@

# ======================= meal enums =======================
W "$main\meal\MealType.java" @'
package com.sustainabledining.meal;

public enum MealType { BREAKFAST, LUNCH, DINNER }
'@

W "$main\meal\Phase.java" @'
package com.sustainabledining.meal;

public enum Phase { BASELINE, WARMUP, ADAPTIVE }
'@

W "$main\meal\EvalStatus.java" @'
package com.sustainabledining.meal;

public enum EvalStatus { OK, EXCLUDED_ZERO_ATTENDANCE, REFERENCE_INCOMPLETE }
'@

W "$main\meal\ItemRole.java" @'
package com.sustainabledining.meal;

public enum ItemRole { ELIGIBLE, FIXED }
'@

W "$main\meal\MealState.java" @'
package com.sustainabledining.meal;

/**
 * Meal lifecycle. A meal moves forward exactly one step at a time:
 * PLANNED -> RECOMMENDED -> DEPLOYED -> OBSERVED -> EVALUATED.
 * No skipping, no going back (corrections are handled by replay, which supersedes records).
 */
public enum MealState {
    PLANNED, RECOMMENDED, DEPLOYED, OBSERVED, EVALUATED;

    public boolean canMoveTo(MealState next) {
        return next.ordinal() == this.ordinal() + 1;
    }
}
'@

# ======================= semester =======================
W "$main\semester\SemesterMode.java" @'
package com.sustainabledining.semester;

public enum SemesterMode { LIVE, SIMULATED_DEMO }
'@

W "$main\semester\Semester.java" @'
package com.sustainabledining.semester;

import com.sustainabledining.config.ExperimentConfig;
import jakarta.persistence.*;
import java.time.LocalDate;
import java.time.OffsetDateTime;
import java.util.UUID;

@Entity
@Table(name = "semester")
public class Semester {
    @Id
    @GeneratedValue(strategy = GenerationType.UUID)
    private UUID id;

    @Column(nullable = false, length = 100)
    private String name;

    @Enumerated(EnumType.STRING)
    @Column(nullable = false, length = 20)
    private SemesterMode mode;

    @Column(name = "start_date", nullable = false)
    private LocalDate startDate;

    @Column(name = "enrolled_students", nullable = false)
    private int enrolledStudents;

    @ManyToOne(fetch = FetchType.LAZY, optional = false)
    @JoinColumn(name = "config_id", nullable = false)
    private ExperimentConfig config;

    @Column(name = "sim_seed")
    private Integer simSeed;

    @Column(name = "sim_scenario", length = 40)
    private String simScenario;

    @Column(name = "reference_model_id")
    private UUID referenceModelId;

    @Column(name = "created_at", nullable = false, updatable = false)
    private OffsetDateTime createdAt;

    protected Semester() {}

    public Semester(String name, SemesterMode mode, LocalDate startDate, int enrolledStudents,
                    ExperimentConfig config, Integer simSeed, String simScenario) {
        this.name = name;
        this.mode = mode;
        this.startDate = startDate;
        this.enrolledStudents = enrolledStudents;
        this.config = config;
        this.simSeed = simSeed;
        this.simScenario = simScenario;
    }

    @PrePersist
    void onCreate() { createdAt = OffsetDateTime.now(); }

    public void setReferenceModelId(UUID referenceModelId) { this.referenceModelId = referenceModelId; }

    public UUID getId() { return id; }
    public String getName() { return name; }
    public SemesterMode getMode() { return mode; }
    public LocalDate getStartDate() { return startDate; }
    public int getEnrolledStudents() { return enrolledStudents; }
    public ExperimentConfig getConfig() { return config; }
    public Integer getSimSeed() { return simSeed; }
    public String getSimScenario() { return simScenario; }
    public UUID getReferenceModelId() { return referenceModelId; }
    public OffsetDateTime getCreatedAt() { return createdAt; }
}
'@

W "$main\semester\ServingSlot.java" @'
package com.sustainabledining.semester;

import jakarta.persistence.*;
import java.math.BigDecimal;
import java.util.UUID;

/** One position on the serving line. Visibility 1.0 = most prominent. Fixed slots never move. */
@Entity
@Table(name = "serving_slot")
public class ServingSlot {
    @Id
    @GeneratedValue(strategy = GenerationType.UUID)
    private UUID id;

    @ManyToOne(fetch = FetchType.LAZY, optional = false)
    @JoinColumn(name = "semester_id", nullable = false)
    private Semester semester;

    @Column(name = "slot_index", nullable = false)
    private int slotIndex;

    @Column(nullable = false, precision = 4, scale = 3)
    private BigDecimal visibility;

    @Column(name = "eligible_slot", nullable = false)
    private boolean eligibleSlot;

    protected ServingSlot() {}

    public ServingSlot(Semester semester, int slotIndex, BigDecimal visibility, boolean eligibleSlot) {
        this.semester = semester;
        this.slotIndex = slotIndex;
        this.visibility = visibility;
        this.eligibleSlot = eligibleSlot;
    }

    public UUID getId() { return id; }
    public Semester getSemester() { return semester; }
    public int getSlotIndex() { return slotIndex; }
    public BigDecimal getVisibility() { return visibility; }
    public boolean isEligibleSlot() { return eligibleSlot; }
}
'@

W "$main\semester\SemesterRepository.java" @'
package com.sustainabledining.semester;

import java.util.List;
import java.util.UUID;
import org.springframework.data.jpa.repository.JpaRepository;

public interface SemesterRepository extends JpaRepository<Semester, UUID> {
    List<Semester> findAllByOrderByCreatedAtDesc();
}
'@

W "$main\semester\ServingSlotRepository.java" @'
package com.sustainabledining.semester;

import java.util.List;
import java.util.UUID;
import org.springframework.data.jpa.repository.JpaRepository;

public interface ServingSlotRepository extends JpaRepository<ServingSlot, UUID> {
    List<ServingSlot> findBySemesterIdOrderBySlotIndexAsc(UUID semesterId);
}
'@

W "$main\semester\SemesterDtos.java" @'
package com.sustainabledining.semester;

import com.sustainabledining.meal.Phase;
import jakarta.validation.constraints.*;
import java.math.BigDecimal;
import java.time.LocalDate;
import java.util.List;
import java.util.Map;
import java.util.UUID;

public final class SemesterDtos {
    private SemesterDtos() {}

    /** configVersion defaults to "v1"; eligibleSlots defaults to 3; fixedSlots defaults to 2.
     *  simSeed and simScenario are required for SIMULATED_DEMO and forbidden for LIVE. */
    public record CreateSemesterRequest(
            @NotBlank @Size(max = 100) String name,
            @NotNull SemesterMode mode,
            @NotNull LocalDate startDate,
            @NotNull @Min(1) Integer enrolledStudents,
            @Size(max = 32) String configVersion,
            @Min(1) @Max(10) Integer eligibleSlots,
            @Min(0) @Max(10) Integer fixedSlots,
            @Min(0) Integer simSeed,
            @Size(max = 40) String simScenario) {}

    public record SlotResponse(int slotIndex, BigDecimal visibility, boolean eligibleSlot) {}

    public record SemesterResponse(UUID id, String name, SemesterMode mode, LocalDate startDate, int enrolledStudents,
                                   String configVersion, Integer simSeed, String simScenario, boolean referenceFitted,
                                   long mealCount, Map<Phase, Long> mealsByPhase, List<SlotResponse> slots) {}
}
'@

W "$main\semester\SemesterService.java" @'
package com.sustainabledining.semester;

import com.sustainabledining.common.ApiException;
import com.sustainabledining.config.ConfigView;
import com.sustainabledining.config.ExperimentConfig;
import com.sustainabledining.config.ExperimentConfigRepository;
import com.sustainabledining.meal.MealPeriod;
import com.sustainabledining.meal.MealPeriodRepository;
import com.sustainabledining.meal.MealType;
import com.sustainabledining.meal.Phase;
import com.sustainabledining.semester.SemesterDtos.CreateSemesterRequest;
import com.sustainabledining.semester.SemesterDtos.SemesterResponse;
import com.sustainabledining.semester.SemesterDtos.SlotResponse;
import java.math.BigDecimal;
import java.math.RoundingMode;
import java.util.ArrayList;
import java.util.EnumMap;
import java.util.List;
import java.util.Map;
import java.util.Set;
import java.util.UUID;
import org.springframework.stereotype.Service;
import org.springframework.transaction.annotation.Transactional;

@Service
@Transactional
public class SemesterService {
    public static final Set<String> SCENARIOS = Set.of("NO_PLACEMENT_EFFECT", "SUCCESSFUL_NUDGING",
            "FAILED_SUBSTITUTION", "NUDGE_FATIGUE", "CHANGING_PREFERENCES", "CONTEXT_DEPENDENT", "AVOIDANCE_STRESS");
    private static final BigDecimal FIXED_SLOT_VISIBILITY = new BigDecimal("0.500");

    private final SemesterRepository semesters;
    private final ServingSlotRepository slots;
    private final MealPeriodRepository meals;
    private final ExperimentConfigRepository configs;

    public SemesterService(SemesterRepository semesters, ServingSlotRepository slots, MealPeriodRepository meals,
                           ExperimentConfigRepository configs) {
        this.semesters = semesters;
        this.slots = slots;
        this.meals = meals;
        this.configs = configs;
    }

    /** Creates the semester, its serving line and the whole meal schedule (all meals start PLANNED). */
    public SemesterResponse create(CreateSemesterRequest r) {
        validateMode(r);
        String version = r.configVersion() == null ? "v1" : r.configVersion();
        ExperimentConfig config = configs.findByVersion(version)
                .orElseThrow(() -> ApiException.notFound("config", version));
        ConfigView cfg = new ConfigView(config.getBody());

        Semester semester = semesters.save(new Semester(r.name().trim(), r.mode(), r.startDate(),
                r.enrolledStudents(), config, r.simSeed(), r.simScenario()));
        createSlots(semester, cfg, r.eligibleSlots() == null ? 3 : r.eligibleSlots(),
                r.fixedSlots() == null ? 2 : r.fixedSlots());
        createMeals(semester, cfg);
        return toResponse(semester);
    }

    @Transactional(readOnly = true)
    public List<SemesterResponse> list() {
        return semesters.findAllByOrderByCreatedAtDesc().stream().map(this::toResponse).toList();
    }

    @Transactional(readOnly = true)
    public SemesterResponse get(UUID id) {
        return toResponse(load(id));
    }

    @Transactional(readOnly = true)
    public Semester load(UUID id) {
        return semesters.findById(id).orElseThrow(() -> ApiException.notFound("semester", id));
    }

    private void validateMode(CreateSemesterRequest r) {
        boolean hasSim = r.simSeed() != null || r.simScenario() != null;
        if (r.mode() == SemesterMode.LIVE && hasSim) {
            throw ApiException.unprocessable("INVALID_MODE", "LIVE semesters cannot have simSeed or simScenario");
        }
        if (r.mode() == SemesterMode.SIMULATED_DEMO) {
            if (r.simSeed() == null || r.simScenario() == null) {
                throw ApiException.unprocessable("INVALID_MODE", "SIMULATED_DEMO semesters need simSeed and simScenario");
            }
            if (!SCENARIOS.contains(r.simScenario())) {
                throw ApiException.unprocessable("INVALID_MODE", "unknown simScenario '" + r.simScenario() + "'");
            }
        }
    }

    /** Eligible slots get evenly spaced visibility from max down to min; fixed slots get 0.5. */
    private void createSlots(Semester semester, ConfigView cfg, int eligible, int fixed) {
        double vmax = cfg.getDouble("layout.eligible_slot_visibility_max");
        double vmin = cfg.getDouble("layout.eligible_slot_visibility_min");
        List<ServingSlot> list = new ArrayList<>();
        for (int k = 0; k < eligible; k++) {
            double v = eligible == 1 ? vmax : vmax - (vmax - vmin) * k / (eligible - 1);
            list.add(new ServingSlot(semester, k + 1, BigDecimal.valueOf(v).setScale(3, RoundingMode.HALF_UP), true));
        }
        for (int k = 0; k < fixed; k++) {
            list.add(new ServingSlot(semester, eligible + k + 1, FIXED_SLOT_VISIBILITY, false));
        }
        slots.saveAll(list);
    }

    /** Same indexing as the Python harness: meal t is day t/3, meal type t%3; phase follows the config weeks. */
    private void createMeals(Semester semester, ConfigView cfg) {
        int weeks = cfg.getInt("semester.weeks");
        int days = cfg.getInt("semester.days_per_week");
        List<String> types = cfg.getStringList("semester.meal_types");
        int baselineWeeks = cfg.getInt("semester.baseline_weeks");
        int warmupWeeks = cfg.getInt("semester.warmup_weeks");
        int perWeek = days * types.size();

        List<MealPeriod> list = new ArrayList<>();
        for (int t = 0; t < weeks * perWeek; t++) {
            int week = t / perWeek;
            Phase phase = week < baselineWeeks ? Phase.BASELINE
                    : week < baselineWeeks + warmupWeeks ? Phase.WARMUP : Phase.ADAPTIVE;
            list.add(new MealPeriod(semester, t, semester.getStartDate().plusDays(t / types.size()),
                    MealType.valueOf(types.get(t % types.size())), phase));
        }
        meals.saveAll(list);
    }

    private SemesterResponse toResponse(Semester s) {
        List<SlotResponse> slotList = slots.findBySemesterIdOrderBySlotIndexAsc(s.getId()).stream()
                .map(x -> new SlotResponse(x.getSlotIndex(), x.getVisibility(), x.isEligibleSlot()))
                .toList();
        Map<Phase, Long> byPhase = new EnumMap<>(Phase.class);
        for (Phase p : Phase.values()) {
            byPhase.put(p, meals.countBySemesterIdAndPhase(s.getId(), p));
        }
        return new SemesterResponse(s.getId(), s.getName(), s.getMode(), s.getStartDate(), s.getEnrolledStudents(),
                s.getConfig().getVersion(), s.getSimSeed(), s.getSimScenario(), s.getReferenceModelId() != null,
                meals.countBySemesterId(s.getId()), byPhase, slotList);
    }
}
'@

W "$main\semester\SemesterController.java" @'
package com.sustainabledining.semester;

import com.sustainabledining.meal.MealDtos.MealDetail;
import com.sustainabledining.meal.MealDtos.MealSummary;
import com.sustainabledining.meal.MealService;
import com.sustainabledining.meal.MealState;
import com.sustainabledining.semester.SemesterDtos.CreateSemesterRequest;
import com.sustainabledining.semester.SemesterDtos.SemesterResponse;
import jakarta.validation.Valid;
import java.util.List;
import java.util.UUID;
import org.springframework.http.HttpStatus;
import org.springframework.web.bind.annotation.*;

@RestController
@RequestMapping("/api/semesters")
public class SemesterController {
    private final SemesterService semesters;
    private final MealService meals;

    public SemesterController(SemesterService semesters, MealService meals) {
        this.semesters = semesters;
        this.meals = meals;
    }

    @PostMapping
    @ResponseStatus(HttpStatus.CREATED)
    public SemesterResponse create(@Valid @RequestBody CreateSemesterRequest request) {
        return semesters.create(request);
    }

    @GetMapping
    public List<SemesterResponse> list() {
        return semesters.list();
    }

    @GetMapping("/{id}")
    public SemesterResponse get(@PathVariable UUID id) {
        return semesters.get(id);
    }

    @GetMapping("/{id}/meals")
    public List<MealSummary> meals(@PathVariable UUID id, @RequestParam(required = false) MealState state) {
        return meals.list(id, state);
    }

    /** The meal the manager should work on now: the earliest meal that is not yet EVALUATED. */
    @GetMapping("/{id}/meals/next")
    public MealDetail next(@PathVariable UUID id) {
        return meals.next(id);
    }
}
'@

# ======================= meals and menus =======================
W "$main\meal\MealPeriod.java" @'
package com.sustainabledining.meal;

import com.sustainabledining.common.ApiException;
import com.sustainabledining.semester.Semester;
import jakarta.persistence.*;
import java.time.LocalDate;
import java.time.OffsetDateTime;
import java.util.ArrayList;
import java.util.List;
import java.util.UUID;

@Entity
@Table(name = "meal_period")
public class MealPeriod {
    @Id
    @GeneratedValue(strategy = GenerationType.UUID)
    private UUID id;

    @ManyToOne(fetch = FetchType.LAZY, optional = false)
    @JoinColumn(name = "semester_id", nullable = false)
    private Semester semester;

    @Column(name = "meal_index", nullable = false)
    private int mealIndex;

    @Column(name = "meal_date", nullable = false)
    private LocalDate mealDate;

    @Enumerated(EnumType.STRING)
    @Column(name = "meal_type", nullable = false, length = 10)
    private MealType mealType;

    @Enumerated(EnumType.STRING)
    @Column(nullable = false, length = 10)
    private Phase phase;

    @Column(name = "expected_attendance", nullable = false)
    private int expectedAttendance;

    @Enumerated(EnumType.STRING)
    @Column(nullable = false, length = 12)
    private MealState state = MealState.PLANNED;

    @Enumerated(EnumType.STRING)
    @Column(name = "eval_status", length = 30)
    private EvalStatus evalStatus;

    @Column(name = "force_p0", nullable = false)
    private boolean forceP0;

    @Column(name = "created_at", nullable = false, updatable = false)
    private OffsetDateTime createdAt;

    @OneToMany(mappedBy = "meal", cascade = CascadeType.ALL, orphanRemoval = true)
    @OrderBy("standardSlot ASC")
    private List<MenuItem> menuItems = new ArrayList<>();

    protected MealPeriod() {}

    public MealPeriod(Semester semester, int mealIndex, LocalDate mealDate, MealType mealType, Phase phase) {
        this.semester = semester;
        this.mealIndex = mealIndex;
        this.mealDate = mealDate;
        this.mealType = mealType;
        this.phase = phase;
    }

    @PrePersist
    void onCreate() { createdAt = OffsetDateTime.now(); }

    /** The only way to change state: one forward step at a time. */
    public void transitionTo(MealState next) {
        if (!state.canMoveTo(next)) {
            throw ApiException.conflict("ILLEGAL_TRANSITION",
                    "meal " + mealIndex + " cannot move from " + state + " to " + next);
        }
        state = next;
    }

    public void setExpectedAttendance(int expectedAttendance) { this.expectedAttendance = expectedAttendance; }
    public void setEvalStatus(EvalStatus evalStatus) { this.evalStatus = evalStatus; }
    public void setForceP0(boolean forceP0) { this.forceP0 = forceP0; }

    public UUID getId() { return id; }
    public Semester getSemester() { return semester; }
    public int getMealIndex() { return mealIndex; }
    public LocalDate getMealDate() { return mealDate; }
    public MealType getMealType() { return mealType; }
    public Phase getPhase() { return phase; }
    public int getExpectedAttendance() { return expectedAttendance; }
    public MealState getState() { return state; }
    public EvalStatus getEvalStatus() { return evalStatus; }
    public boolean isForceP0() { return forceP0; }
    public List<MenuItem> getMenuItems() { return menuItems; }
}
'@

W "$main\meal\MenuItem.java" @'
package com.sustainabledining.meal;

import com.sustainabledining.catalog.Dish;
import jakarta.persistence.*;
import java.math.BigDecimal;
import java.util.UUID;

/** A dish on one meal's menu. Carbon factor and portion mass are COPIED from the dish when the menu
 *  is saved, so editing the dish later never changes past results. */
@Entity
@Table(name = "menu_item")
public class MenuItem {
    @Id
    @GeneratedValue(strategy = GenerationType.UUID)
    private UUID id;

    @ManyToOne(fetch = FetchType.LAZY, optional = false)
    @JoinColumn(name = "meal_id", nullable = false)
    private MealPeriod meal;

    @ManyToOne(fetch = FetchType.LAZY, optional = false)
    @JoinColumn(name = "dish_id", nullable = false)
    private Dish dish;

    @Enumerated(EnumType.STRING)
    @Column(nullable = false, length = 10)
    private ItemRole role;

    @Column(name = "standard_slot", nullable = false)
    private int standardSlot;

    @Column(name = "carbon_factor_snapshot", nullable = false, precision = 8, scale = 4)
    private BigDecimal carbonFactorSnapshot;

    @Column(name = "portion_mass_snapshot", nullable = false, precision = 8, scale = 2)
    private BigDecimal portionMassSnapshot;

    @Column(name = "carbon_score", nullable = false, precision = 7, scale = 6)
    private BigDecimal carbonScore;

    protected MenuItem() {}

    public MenuItem(MealPeriod meal, Dish dish, ItemRole role, int standardSlot, BigDecimal carbonFactorSnapshot,
                    BigDecimal portionMassSnapshot, BigDecimal carbonScore) {
        this.meal = meal;
        this.dish = dish;
        this.role = role;
        this.standardSlot = standardSlot;
        this.carbonFactorSnapshot = carbonFactorSnapshot;
        this.portionMassSnapshot = portionMassSnapshot;
        this.carbonScore = carbonScore;
    }

    public UUID getId() { return id; }
    public MealPeriod getMeal() { return meal; }
    public Dish getDish() { return dish; }
    public ItemRole getRole() { return role; }
    public int getStandardSlot() { return standardSlot; }
    public BigDecimal getCarbonFactorSnapshot() { return carbonFactorSnapshot; }
    public BigDecimal getPortionMassSnapshot() { return portionMassSnapshot; }
    public BigDecimal getCarbonScore() { return carbonScore; }
}
'@

W "$main\meal\MealPeriodRepository.java" @'
package com.sustainabledining.meal;

import java.util.List;
import java.util.Optional;
import java.util.UUID;
import org.springframework.data.jpa.repository.JpaRepository;

public interface MealPeriodRepository extends JpaRepository<MealPeriod, UUID> {
    List<MealPeriod> findBySemesterIdOrderByMealIndexAsc(UUID semesterId);
    List<MealPeriod> findBySemesterIdAndStateOrderByMealIndexAsc(UUID semesterId, MealState state);
    Optional<MealPeriod> findBySemesterIdAndMealIndex(UUID semesterId, int mealIndex);
    Optional<MealPeriod> findFirstBySemesterIdAndStateNotOrderByMealIndexAsc(UUID semesterId, MealState state);
    boolean existsBySemesterIdAndMealIndexLessThanAndStateNot(UUID semesterId, int mealIndex, MealState state);
    long countBySemesterId(UUID semesterId);
    long countBySemesterIdAndPhase(UUID semesterId, Phase phase);
}
'@

W "$main\meal\MealDtos.java" @'
package com.sustainabledining.meal;

import jakarta.validation.Valid;
import jakarta.validation.constraints.*;
import java.math.BigDecimal;
import java.time.LocalDate;
import java.util.List;
import java.util.UUID;

public final class MealDtos {
    private MealDtos() {}

    public record PlanItem(@NotNull UUID dishId, @NotNull ItemRole role, @NotNull @Min(1) Integer standardSlot) {}

    public record PlanRequest(@NotNull @Min(0) Integer expectedAttendance,
                              @NotEmpty @Valid List<PlanItem> items) {}

    public record MenuItemResponse(UUID id, UUID dishId, String dishName, String category, ItemRole role,
                                   int standardSlot, BigDecimal carbonFactorSnapshot, BigDecimal portionMassSnapshot,
                                   BigDecimal carbonScore) {}

    public record MealSummary(UUID id, int mealIndex, LocalDate date, MealType mealType, Phase phase,
                              MealState state, int expectedAttendance) {}

    public record MealDetail(UUID id, UUID semesterId, int mealIndex, LocalDate date, MealType mealType, Phase phase,
                             MealState state, EvalStatus evalStatus, boolean forceP0, int expectedAttendance,
                             List<MenuItemResponse> items) {}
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

    /** Meals run strictly in order, so the learner always sees a complete history. Used by the workflow (6c). */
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
        MealPeriod meal = load(mealId);
        if (meal.getState() != MealState.PLANNED) {
            throw ApiException.conflict("NOT_PLANNABLE",
                    "the menu can only be changed while the meal is PLANNED (it is " + meal.getState() + ")");
        }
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

        // Delete the old rows BEFORE inserting new ones: Hibernate would otherwise insert first and hit the
        // unique (meal_id, standard_slot) constraint when a menu is re-planned with the same slots.
        meal.getMenuItems().clear();
        meals.saveAndFlush(meal);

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

    static MealSummary toSummary(MealPeriod m) {
        return new MealSummary(m.getId(), m.getMealIndex(), m.getMealDate(), m.getMealType(), m.getPhase(),
                m.getState(), m.getExpectedAttendance());
    }

    static MealDetail toDetail(MealPeriod m) {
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

W "$main\meal\MealController.java" @'
package com.sustainabledining.meal;

import com.sustainabledining.meal.MealDtos.MealDetail;
import com.sustainabledining.meal.MealDtos.PlanRequest;
import jakarta.validation.Valid;
import java.util.UUID;
import org.springframework.web.bind.annotation.*;

@RestController
@RequestMapping("/api/meals")
public class MealController {
    private final MealService service;

    public MealController(MealService service) {
        this.service = service;
    }

    @GetMapping("/{id}")
    public MealDetail get(@PathVariable UUID id) {
        return service.get(id);
    }

    /** Set (or replace) the menu and expected attendance of a PLANNED meal. */
    @PutMapping("/{id}/plan")
    public MealDetail plan(@PathVariable UUID id, @Valid @RequestBody PlanRequest request) {
        return service.plan(id, request);
    }
}
'@

# ======================= tests =======================
W "$test\meal\MealStateTest.java" @'
package com.sustainabledining.meal;

import static org.assertj.core.api.Assertions.assertThat;
import static org.assertj.core.api.Assertions.assertThatThrownBy;

import com.sustainabledining.common.ApiException;
import java.time.LocalDate;
import org.junit.jupiter.api.Test;

class MealStateTest {
    @Test
    void eachForwardStepIsAllowed() {
        MealState[] s = MealState.values();
        for (int i = 0; i + 1 < s.length; i++) {
            assertThat(s[i].canMoveTo(s[i + 1])).as(s[i] + " -> " + s[i + 1]).isTrue();
        }
    }

    @Test
    void skippingAStepIsRejected() {
        assertThat(MealState.PLANNED.canMoveTo(MealState.DEPLOYED)).isFalse();
        assertThat(MealState.RECOMMENDED.canMoveTo(MealState.EVALUATED)).isFalse();
    }

    @Test
    void goingBackIsRejected() {
        assertThat(MealState.DEPLOYED.canMoveTo(MealState.RECOMMENDED)).isFalse();
        assertThat(MealState.EVALUATED.canMoveTo(MealState.PLANNED)).isFalse();
    }

    @Test
    void evaluatedIsTerminal() {
        for (MealState next : MealState.values()) {
            assertThat(MealState.EVALUATED.canMoveTo(next)).isFalse();
        }
    }

    @Test
    void entityEnforcesTheStateMachine() {
        MealPeriod meal = new MealPeriod(null, 0, LocalDate.of(2026, 7, 6), MealType.BREAKFAST, Phase.BASELINE);
        meal.transitionTo(MealState.RECOMMENDED);
        assertThat(meal.getState()).isEqualTo(MealState.RECOMMENDED);
        assertThatThrownBy(() -> meal.transitionTo(MealState.OBSERVED))
                .isInstanceOf(ApiException.class)
                .hasMessageContaining("cannot move from RECOMMENDED to OBSERVED");
    }
}
'@

W "$test\semester\SemesterControllerTest.java" @'
package com.sustainabledining.semester;

import static org.springframework.test.web.servlet.request.MockMvcRequestBuilders.*;
import static org.springframework.test.web.servlet.result.MockMvcResultMatchers.*;

import com.fasterxml.jackson.databind.ObjectMapper;
import org.junit.jupiter.api.Test;
import org.springframework.beans.factory.annotation.Autowired;
import org.springframework.boot.test.autoconfigure.web.servlet.AutoConfigureMockMvc;
import org.springframework.boot.test.context.SpringBootTest;
import org.springframework.http.MediaType;
import org.springframework.test.context.ActiveProfiles;
import org.springframework.test.web.servlet.MockMvc;
import org.springframework.transaction.annotation.Transactional;

@SpringBootTest
@AutoConfigureMockMvc
@ActiveProfiles("test")
@Transactional
class SemesterControllerTest {
    @Autowired MockMvc mvc;
    @Autowired ObjectMapper mapper;

    private static final String LIVE = """
        {"name": "Monsoon 2026", "mode": "LIVE", "startDate": "2026-07-06", "enrolledStudents": 1000}
        """;

    private String create(String body) throws Exception {
        String json = mvc.perform(post("/api/semesters").contentType(MediaType.APPLICATION_JSON).content(body))
                .andExpect(status().isCreated())
                .andReturn().getResponse().getContentAsString();
        return mapper.readTree(json).get("id").asText();
    }

    @Test
    void creatingASemesterGeneratesTheWholeSchedule() throws Exception {
        mvc.perform(post("/api/semesters").contentType(MediaType.APPLICATION_JSON).content(LIVE))
                .andExpect(status().isCreated())
                .andExpect(jsonPath("$.configVersion").value("v1"))
                .andExpect(jsonPath("$.mealCount").value(336))
                .andExpect(jsonPath("$.mealsByPhase.BASELINE").value(42))
                .andExpect(jsonPath("$.mealsByPhase.WARMUP").value(21))
                .andExpect(jsonPath("$.mealsByPhase.ADAPTIVE").value(273))
                .andExpect(jsonPath("$.slots.length()").value(5))
                .andExpect(jsonPath("$.slots[0].visibility").value(1.0))
                .andExpect(jsonPath("$.slots[1].visibility").value(0.6))
                .andExpect(jsonPath("$.slots[2].visibility").value(0.2))
                .andExpect(jsonPath("$.slots[3].eligibleSlot").value(false))
                .andExpect(jsonPath("$.referenceFitted").value(false));
    }

    @Test
    void mealsFollowTheHarnessIndexing() throws Exception {
        String id = create(LIVE);
        mvc.perform(get("/api/semesters/" + id + "/meals"))
                .andExpect(status().isOk())
                .andExpect(jsonPath("$.length()").value(336))
                .andExpect(jsonPath("$[0].mealType").value("BREAKFAST"))
                .andExpect(jsonPath("$[0].date").value("2026-07-06"))
                .andExpect(jsonPath("$[1].mealType").value("LUNCH"))
                .andExpect(jsonPath("$[2].mealType").value("DINNER"))
                .andExpect(jsonPath("$[3].date").value("2026-07-07"))
                .andExpect(jsonPath("$[41].phase").value("BASELINE"))
                .andExpect(jsonPath("$[42].phase").value("WARMUP"))
                .andExpect(jsonPath("$[63].phase").value("ADAPTIVE"))
                .andExpect(jsonPath("$[0].state").value("PLANNED"));
    }

    @Test
    void nextMealStartsAtTheFirstMeal() throws Exception {
        String id = create(LIVE);
        mvc.perform(get("/api/semesters/" + id + "/meals/next"))
                .andExpect(status().isOk())
                .andExpect(jsonPath("$.mealIndex").value(0))
                .andExpect(jsonPath("$.items.length()").value(0));
    }

    @Test
    void demoModeNeedsAValidSeedAndScenario() throws Exception {
        String noSeed = """
            {"name": "Demo", "mode": "SIMULATED_DEMO", "startDate": "2026-07-06", "enrolledStudents": 1000}
            """;
        String badScenario = """
            {"name": "Demo", "mode": "SIMULATED_DEMO", "startDate": "2026-07-06", "enrolledStudents": 1000,
             "simSeed": 100, "simScenario": "MADE_UP"}
            """;
        String liveWithSeed = """
            {"name": "Live", "mode": "LIVE", "startDate": "2026-07-06", "enrolledStudents": 1000, "simSeed": 1}
            """;
        for (String body : new String[] {noSeed, badScenario, liveWithSeed}) {
            mvc.perform(post("/api/semesters").contentType(MediaType.APPLICATION_JSON).content(body))
                    .andExpect(status().isUnprocessableEntity())
                    .andExpect(jsonPath("$.error").value("INVALID_MODE"));
        }
        String ok = """
            {"name": "Demo", "mode": "SIMULATED_DEMO", "startDate": "2026-07-06", "enrolledStudents": 1000,
             "simSeed": 100, "simScenario": "FAILED_SUBSTITUTION"}
            """;
        mvc.perform(post("/api/semesters").contentType(MediaType.APPLICATION_JSON).content(ok))
                .andExpect(status().isCreated())
                .andExpect(jsonPath("$.simScenario").value("FAILED_SUBSTITUTION"));
    }

    @Test
    void unknownConfigVersionIs404() throws Exception {
        String body = """
            {"name": "X", "mode": "LIVE", "startDate": "2026-07-06", "enrolledStudents": 1000, "configVersion": "v99"}
            """;
        mvc.perform(post("/api/semesters").contentType(MediaType.APPLICATION_JSON).content(body))
                .andExpect(status().isNotFound());
    }

    @Test
    void missingFieldsAre400() throws Exception {
        mvc.perform(post("/api/semesters").contentType(MediaType.APPLICATION_JSON).content("{\"mode\": \"LIVE\"}"))
                .andExpect(status().isBadRequest())
                .andExpect(jsonPath("$.error").value("VALIDATION_FAILED"))
                .andExpect(jsonPath("$.details[?(@.field == 'name')]").exists())
                .andExpect(jsonPath("$.details[?(@.field == 'startDate')]").exists());
    }
}
'@

W "$test\meal\MealPlanTest.java" @'
package com.sustainabledining.meal;

import static org.assertj.core.api.Assertions.assertThat;
import static org.springframework.test.web.servlet.request.MockMvcRequestBuilders.*;
import static org.springframework.test.web.servlet.result.MockMvcResultMatchers.*;

import com.sustainabledining.catalog.Dish;
import com.sustainabledining.catalog.DishRepository;
import com.sustainabledining.semester.SemesterDtos.CreateSemesterRequest;
import com.sustainabledining.semester.SemesterMode;
import com.sustainabledining.semester.SemesterService;
import jakarta.persistence.EntityManager;
import java.math.BigDecimal;
import java.time.LocalDate;
import java.util.UUID;
import org.junit.jupiter.api.BeforeEach;
import org.junit.jupiter.api.Test;
import org.springframework.beans.factory.annotation.Autowired;
import org.springframework.boot.test.autoconfigure.web.servlet.AutoConfigureMockMvc;
import org.springframework.boot.test.context.SpringBootTest;
import org.springframework.http.MediaType;
import org.springframework.jdbc.core.JdbcTemplate;
import org.springframework.test.context.ActiveProfiles;
import org.springframework.test.web.servlet.MockMvc;
import org.springframework.transaction.annotation.Transactional;

@SpringBootTest
@AutoConfigureMockMvc
@ActiveProfiles("test")
@Transactional
class MealPlanTest {
    @Autowired MockMvc mvc;
    @Autowired DishRepository dishes;
    @Autowired SemesterService semesters;
    @Autowired MealPeriodRepository meals;
    @Autowired EntityManager em;
    @Autowired JdbcTemplate jdbc;

    Dish chicken, paneer, dal, rice, chapati;
    UUID semesterId, mealId;

    private Dish dish(String name, String category, String carbon, String mass, boolean eligible) {
        return dishes.save(new Dish(name, category, new BigDecimal(carbon), new BigDecimal(mass), eligible));
    }

    @BeforeEach
    void setUp() {
        chicken = dish("Chicken Curry", "non_veg", "1.60", "150", true);
        paneer = dish("Paneer Masala", "paneer", "0.90", "150", true);
        dal = dish("Dal Tadka", "pulse", "0.35", "180", true);
        rice = dish("Rice", "staple", "0.25", "200", false);
        chapati = dish("Chapati", "staple", "0.08", "40", false);   // catalogue range: 0.08 .. 1.60
        semesterId = semesters.create(new CreateSemesterRequest("Test", SemesterMode.LIVE, LocalDate.of(2026, 7, 6),
                1000, null, null, null, null, null)).id();
        mealId = meals.findBySemesterIdAndMealIndex(semesterId, 0).orElseThrow().getId();
    }

    private String item(Dish d, String role, int slot) {
        return "{\"dishId\": \"" + d.getId() + "\", \"role\": \"" + role + "\", \"standardSlot\": " + slot + "}";
    }

    private String plan(int attendance, String... items) {
        return "{\"expectedAttendance\": " + attendance + ", \"items\": [" + String.join(",", items) + "]}";
    }

    private String fullMenu() {
        return plan(820, item(chicken, "ELIGIBLE", 1), item(paneer, "ELIGIBLE", 2), item(dal, "ELIGIBLE", 3),
                item(rice, "FIXED", 4), item(chapati, "FIXED", 5));
    }

    @Test
    void planSavesTheMenuWithSnapshotsAndScores() throws Exception {
        mvc.perform(put("/api/meals/" + mealId + "/plan").contentType(MediaType.APPLICATION_JSON).content(fullMenu()))
                .andExpect(status().isOk())
                .andExpect(jsonPath("$.expectedAttendance").value(820))
                .andExpect(jsonPath("$.items.length()").value(5))
                .andExpect(jsonPath("$.items[0].dishName").value("Chicken Curry"))
                .andExpect(jsonPath("$.items[0].carbonFactorSnapshot").value(1.6))
                .andExpect(jsonPath("$.items[0].carbonScore").value(1.0))           // catalogue max
                .andExpect(jsonPath("$.items[2].carbonScore").value(0.177632))      // (0.35-0.08)/(1.60-0.08)
                .andExpect(jsonPath("$.items[4].carbonScore").value(0.0))           // catalogue min
                .andExpect(jsonPath("$.items[4].role").value("FIXED"));
    }

    @Test
    void editingADishLaterDoesNotChangeThePlannedMenu() throws Exception {
        mvc.perform(put("/api/meals/" + mealId + "/plan").contentType(MediaType.APPLICATION_JSON).content(fullMenu()))
                .andExpect(status().isOk());
        chicken.update("Chicken Curry", "non_veg", new BigDecimal("2.50"), new BigDecimal("150"), true);
        em.flush();
        em.clear();
        mvc.perform(get("/api/meals/" + mealId))
                .andExpect(jsonPath("$.items[0].carbonFactorSnapshot").value(1.6));
    }

    @Test
    void replanningReplacesTheMenu() throws Exception {
        for (int i = 0; i < 2; i++) {
            mvc.perform(put("/api/meals/" + mealId + "/plan").contentType(MediaType.APPLICATION_JSON).content(fullMenu()))
                    .andExpect(status().isOk());
        }
        Integer rows = jdbc.queryForObject("SELECT count(*) FROM menu_item WHERE meal_id = ?", Integer.class, mealId);
        assertThat(rows).isEqualTo(5);
    }

    @Test
    void eligibleItemInAFixedSlotIsRejected() throws Exception {
        mvc.perform(put("/api/meals/" + mealId + "/plan").contentType(MediaType.APPLICATION_JSON)
                        .content(plan(800, item(chicken, "ELIGIBLE", 4))))
                .andExpect(status().isUnprocessableEntity())
                .andExpect(jsonPath("$.error").value("INVALID_MENU"))
                .andExpect(jsonPath("$.details[?(@.field == 'items[0].role')]").exists());
    }

    @Test
    void duplicateSlotsAndDishesAreRejected() throws Exception {
        mvc.perform(put("/api/meals/" + mealId + "/plan").contentType(MediaType.APPLICATION_JSON)
                        .content(plan(800, item(chicken, "ELIGIBLE", 1), item(chicken, "ELIGIBLE", 1))))
                .andExpect(status().isUnprocessableEntity())
                .andExpect(jsonPath("$.details[?(@.field == 'items[1].standardSlot')]").exists())
                .andExpect(jsonPath("$.details[?(@.field == 'items[1].dishId')]").exists());
    }

    @Test
    void attendanceAboveEnrolmentIsRejected() throws Exception {
        mvc.perform(put("/api/meals/" + mealId + "/plan").contentType(MediaType.APPLICATION_JSON)
                        .content(plan(1200, item(chicken, "ELIGIBLE", 1))))
                .andExpect(status().isUnprocessableEntity())
                .andExpect(jsonPath("$.details[?(@.field == 'expectedAttendance')]").exists());
    }

    @Test
    void inactiveDishIsRejected() throws Exception {
        dal.deactivate();
        em.flush();
        mvc.perform(put("/api/meals/" + mealId + "/plan").contentType(MediaType.APPLICATION_JSON)
                        .content(plan(800, item(dal, "ELIGIBLE", 1))))
                .andExpect(status().isUnprocessableEntity())
                .andExpect(jsonPath("$.details[0].message").value("dish is inactive"));
    }

    @Test
    void emptyMenuIs400() throws Exception {
        mvc.perform(put("/api/meals/" + mealId + "/plan").contentType(MediaType.APPLICATION_JSON).content(plan(800)))
                .andExpect(status().isBadRequest())
                .andExpect(jsonPath("$.error").value("VALIDATION_FAILED"));
    }

    @Test
    void onlyPlannedMealsCanBeChanged() throws Exception {
        MealPeriod meal = meals.findById(mealId).orElseThrow();
        meal.transitionTo(MealState.RECOMMENDED);
        meals.saveAndFlush(meal);
        mvc.perform(put("/api/meals/" + mealId + "/plan").contentType(MediaType.APPLICATION_JSON).content(fullMenu()))
                .andExpect(status().isConflict())
                .andExpect(jsonPath("$.error").value("NOT_PLANNABLE"));
    }
}
'@

Write-Host ""
Write-Host "Done. Now run:  mvn test   (expect 28 tests)"
