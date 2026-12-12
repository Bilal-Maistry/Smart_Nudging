# create_backend.ps1 - fixes the backend folder layout and writes all M6a Java files.
# Put this file in C:\Games\sustainable-dining\backend and run:
#   powershell -ExecutionPolicy Bypass -File .\create_backend.ps1
$ErrorActionPreference = "Stop"
$root = $PSScriptRoot
$utf8 = New-Object System.Text.UTF8Encoding $false   # no BOM: javac rejects files that start with a BOM

function W([string]$rel, [string]$content) {
    $full = Join-Path $root $rel
    New-Item -ItemType Directory -Force -Path (Split-Path $full) | Out-Null
    [System.IO.File]::WriteAllText($full, $content, $utf8)
    Write-Host "wrote $rel"
}

# ---------- 1. fix layout ----------
if (Test-Path "$root\backend\pom.xml") {
    Move-Item "$root\backend\pom.xml" "$root\pom.xml" -Force
    Remove-Item "$root\backend" -Recurse -Force
    Write-Host "moved pom.xml up one level"
}
if (Test-Path "$root\src\main\resources\application-test.yml") {
    New-Item -ItemType Directory -Force -Path "$root\src\test\resources" | Out-Null
    Move-Item "$root\src\main\resources\application-test.yml" "$root\src\test\resources\application-test.yml" -Force
    Write-Host "moved application-test.yml to src\test\resources"
}
if (Test-Path "$root\src\main\resources\db\migration\migration\V1__schema.sql") {
    Move-Item "$root\src\main\resources\db\migration\migration\V1__schema.sql" "$root\src\main\resources\db\migration\V1__schema.sql" -Force
    Remove-Item "$root\src\main\resources\db\migration\migration" -Recurse -Force
    Write-Host "moved V1__schema.sql up one level"
}
foreach ($f in "pom.xml", "src\main\resources\application.yml", "src\main\resources\db\migration\V1__schema.sql") {
    if (-not (Test-Path "$root\$f")) { Write-Warning "MISSING: $f  (create it from the M6a message)" }
}
if (-not (Test-Path "$root\src\test\resources\application-test.yml")) {
    W "src\test\resources\application-test.yml" @'
spring:
  datasource:
    url: ${TEST_DB_URL:jdbc:postgresql://localhost:5432/dining_test}
'@
}

$main = "src\main\java\com\sustainabledining"
$test = "src\test\java\com\sustainabledining"

# ---------- 2. main code ----------
W "$main\DiningApplication.java" @'
package com.sustainabledining;

import org.springframework.boot.SpringApplication;
import org.springframework.boot.autoconfigure.SpringBootApplication;

@SpringBootApplication
public class DiningApplication {
    public static void main(String[] args) {
        SpringApplication.run(DiningApplication.class, args);
    }
}
'@

W "$main\common\ApiError.java" @'
package com.sustainabledining.common;

import java.util.List;

/** Error body for every non-2xx response from the backend's own API. */
public record ApiError(String error, String message, List<Detail> details) {
    public record Detail(String field, String message) {}
}
'@

W "$main\common\ApiException.java" @'
package com.sustainabledining.common;

import java.util.List;
import org.springframework.http.HttpStatus;

public class ApiException extends RuntimeException {
    private final HttpStatus status;
    private final String code;
    private final List<ApiError.Detail> details;

    public ApiException(HttpStatus status, String code, String message, List<ApiError.Detail> details) {
        super(message);
        this.status = status;
        this.code = code;
        this.details = details;
    }

    public static ApiException notFound(String what, Object id) {
        return new ApiException(HttpStatus.NOT_FOUND, "NOT_FOUND", what + " " + id + " not found", List.of());
    }

    public static ApiException conflict(String code, String message) {
        return new ApiException(HttpStatus.CONFLICT, code, message, List.of());
    }

    public static ApiException unprocessable(String code, String message) {
        return new ApiException(HttpStatus.UNPROCESSABLE_ENTITY, code, message, List.of());
    }

    public HttpStatus status() { return status; }
    public String code() { return code; }
    public List<ApiError.Detail> details() { return details; }
}
'@

W "$main\common\GlobalExceptionHandler.java" @'
package com.sustainabledining.common;

import java.util.List;
import org.springframework.dao.DataIntegrityViolationException;
import org.springframework.http.HttpStatus;
import org.springframework.http.ResponseEntity;
import org.springframework.http.converter.HttpMessageNotReadableException;
import org.springframework.web.bind.MethodArgumentNotValidException;
import org.springframework.web.bind.annotation.ExceptionHandler;
import org.springframework.web.bind.annotation.RestControllerAdvice;

@RestControllerAdvice
public class GlobalExceptionHandler {

    @ExceptionHandler(ApiException.class)
    ResponseEntity<ApiError> handleApi(ApiException e) {
        return ResponseEntity.status(e.status()).body(new ApiError(e.code(), e.getMessage(), e.details()));
    }

    @ExceptionHandler(MethodArgumentNotValidException.class)
    ResponseEntity<ApiError> handleValidation(MethodArgumentNotValidException e) {
        List<ApiError.Detail> details = e.getBindingResult().getFieldErrors().stream()
                .map(f -> new ApiError.Detail(f.getField(), f.getDefaultMessage()))
                .toList();
        return ResponseEntity.badRequest().body(new ApiError("VALIDATION_FAILED", "request validation failed", details));
    }

    @ExceptionHandler(HttpMessageNotReadableException.class)
    ResponseEntity<ApiError> handleUnreadable(HttpMessageNotReadableException e) {
        return ResponseEntity.badRequest().body(new ApiError("MALFORMED_JSON", "request body is not valid JSON", List.of()));
    }

    @ExceptionHandler(DataIntegrityViolationException.class)
    ResponseEntity<ApiError> handleIntegrity(DataIntegrityViolationException e) {
        return ResponseEntity.status(HttpStatus.CONFLICT)
                .body(new ApiError("CONSTRAINT_VIOLATION", "the change violates a database constraint", List.of()));
    }
}
'@

W "$main\config\ExperimentConfig.java" @'
package com.sustainabledining.config;

import jakarta.persistence.*;
import java.time.OffsetDateTime;
import java.util.Map;
import java.util.UUID;
import org.hibernate.annotations.JdbcTypeCode;
import org.hibernate.type.SqlTypes;

@Entity
@Table(name = "experiment_config")
public class ExperimentConfig {
    @Id
    @GeneratedValue(strategy = GenerationType.UUID)
    private UUID id;

    @Column(nullable = false, unique = true, length = 32)
    private String version;

    @JdbcTypeCode(SqlTypes.JSON)
    @Column(nullable = false, columnDefinition = "jsonb")
    private Map<String, Object> body;

    @Column(name = "created_at", nullable = false, updatable = false)
    private OffsetDateTime createdAt;

    protected ExperimentConfig() {}

    public ExperimentConfig(String version, Map<String, Object> body) {
        this.version = version;
        this.body = body;
    }

    @PrePersist
    void onCreate() { createdAt = OffsetDateTime.now(); }

    public UUID getId() { return id; }
    public String getVersion() { return version; }
    public Map<String, Object> getBody() { return body; }
    public OffsetDateTime getCreatedAt() { return createdAt; }
}
'@

W "$main\config\ExperimentConfigRepository.java" @'
package com.sustainabledining.config;

import java.util.Optional;
import java.util.UUID;
import org.springframework.data.jpa.repository.JpaRepository;

public interface ExperimentConfigRepository extends JpaRepository<ExperimentConfig, UUID> {
    Optional<ExperimentConfig> findByVersion(String version);
}
'@

W "$main\config\ExperimentConfigLoader.java" @'
package com.sustainabledining.config;

import com.fasterxml.jackson.core.type.TypeReference;
import com.fasterxml.jackson.databind.ObjectMapper;
import java.io.IOException;
import java.nio.file.Files;
import java.nio.file.Path;
import java.util.Map;
import org.slf4j.Logger;
import org.slf4j.LoggerFactory;
import org.springframework.beans.factory.annotation.Value;
import org.springframework.boot.ApplicationArguments;
import org.springframework.boot.ApplicationRunner;
import org.springframework.stereotype.Component;

/**
 * Loads config/experiment_config.*.json (the same file Python uses) into the database at startup.
 * A version is immutable: if the file changed but kept its version, startup fails rather than
 * silently changing an experiment that is already running.
 */
@Component
public class ExperimentConfigLoader implements ApplicationRunner {
    private static final Logger log = LoggerFactory.getLogger(ExperimentConfigLoader.class);

    private final ExperimentConfigRepository repository;
    private final ObjectMapper mapper;
    private final Path configPath;

    public ExperimentConfigLoader(ExperimentConfigRepository repository, ObjectMapper mapper,
                                  @Value("${dining.config-path}") String configPath) {
        this.repository = repository;
        this.mapper = mapper;
        this.configPath = Path.of(configPath);
    }

    @Override
    public void run(ApplicationArguments args) throws IOException {
        Map<String, Object> body = mapper.readValue(Files.readString(configPath), new TypeReference<>() {});
        String version = (String) body.get("version");
        if (version == null || version.isBlank()) {
            throw new IllegalStateException("config file " + configPath + " has no version");
        }
        repository.findByVersion(version).ifPresentOrElse(existing -> {
            if (!mapper.valueToTree(existing.getBody()).equals(mapper.valueToTree(body))) {
                throw new IllegalStateException("config " + version + " changed on disk but versions are immutable; "
                        + "save the change as a new version instead");
            }
        }, () -> {
            repository.save(new ExperimentConfig(version, body));
            log.info("Loaded experiment config {} from {}", version, configPath.toAbsolutePath());
        });
    }
}
'@

W "$main\config\ConfigController.java" @'
package com.sustainabledining.config;

import com.sustainabledining.common.ApiException;
import java.util.List;
import java.util.Map;
import org.springframework.web.bind.annotation.*;

@RestController
@RequestMapping("/api/config")
public class ConfigController {
    private final ExperimentConfigRepository repository;

    public ConfigController(ExperimentConfigRepository repository) {
        this.repository = repository;
    }

    @GetMapping
    public List<String> versions() {
        return repository.findAll().stream().map(ExperimentConfig::getVersion).sorted().toList();
    }

    @GetMapping("/{version}")
    public Map<String, Object> get(@PathVariable String version) {
        return repository.findByVersion(version)
                .orElseThrow(() -> ApiException.notFound("config", version))
                .getBody();
    }
}
'@

W "$main\catalog\Dish.java" @'
package com.sustainabledining.catalog;

import jakarta.persistence.*;
import java.math.BigDecimal;
import java.time.OffsetDateTime;
import java.util.UUID;

@Entity
@Table(name = "dish")
public class Dish {
    @Id
    @GeneratedValue(strategy = GenerationType.UUID)
    private UUID id;

    @Column(nullable = false, unique = true, length = 100)
    private String name;

    @Column(nullable = false, length = 50)
    private String category;

    @Column(name = "carbon_kg_per_serving", nullable = false, precision = 8, scale = 4)
    private BigDecimal carbonKgPerServing;

    @Column(name = "portion_mass_g", nullable = false, precision = 8, scale = 2)
    private BigDecimal portionMassG;

    @Column(name = "eligible_by_default", nullable = false)
    private boolean eligibleByDefault;

    @Column(nullable = false)
    private boolean active = true;

    @Column(name = "created_at", nullable = false, updatable = false)
    private OffsetDateTime createdAt;

    @Column(name = "updated_at", nullable = false)
    private OffsetDateTime updatedAt;

    protected Dish() {}

    public Dish(String name, String category, BigDecimal carbonKgPerServing, BigDecimal portionMassG,
                boolean eligibleByDefault) {
        update(name, category, carbonKgPerServing, portionMassG, eligibleByDefault);
    }

    public void update(String name, String category, BigDecimal carbonKgPerServing, BigDecimal portionMassG,
                       boolean eligibleByDefault) {
        this.name = name;
        this.category = category;
        this.carbonKgPerServing = carbonKgPerServing;
        this.portionMassG = portionMassG;
        this.eligibleByDefault = eligibleByDefault;
    }

    public void deactivate() { this.active = false; }

    @PrePersist
    void onCreate() { createdAt = updatedAt = OffsetDateTime.now(); }

    @PreUpdate
    void onUpdate() { updatedAt = OffsetDateTime.now(); }

    public UUID getId() { return id; }
    public String getName() { return name; }
    public String getCategory() { return category; }
    public BigDecimal getCarbonKgPerServing() { return carbonKgPerServing; }
    public BigDecimal getPortionMassG() { return portionMassG; }
    public boolean isEligibleByDefault() { return eligibleByDefault; }
    public boolean isActive() { return active; }
}
'@

W "$main\catalog\DishRepository.java" @'
package com.sustainabledining.catalog;

import java.util.List;
import java.util.Optional;
import java.util.UUID;
import org.springframework.data.jpa.repository.JpaRepository;

public interface DishRepository extends JpaRepository<Dish, UUID> {
    List<Dish> findAllByOrderByNameAsc();
    List<Dish> findByActiveTrueOrderByNameAsc();
    Optional<Dish> findByNameIgnoreCase(String name);
}
'@

W "$main\catalog\DishDtos.java" @'
package com.sustainabledining.catalog;

import jakarta.validation.constraints.*;
import java.math.BigDecimal;
import java.util.UUID;

/** Request/response shapes for the dish API. The backend's own API uses camelCase JSON;
 *  only the Java-to-Python contracts use snake_case. */
public final class DishDtos {
    private DishDtos() {}

    public record DishRequest(
            @NotBlank @Size(max = 100) String name,
            @NotBlank @Size(max = 50) String category,
            @NotNull @DecimalMin("0.0") @Digits(integer = 4, fraction = 4) BigDecimal carbonKgPerServing,
            @NotNull @DecimalMin(value = "0.0", inclusive = false) @Digits(integer = 6, fraction = 2) BigDecimal portionMassG,
            @NotNull Boolean eligibleByDefault) {}

    public record DishResponse(UUID id, String name, String category, BigDecimal carbonKgPerServing,
                               BigDecimal portionMassG, boolean eligibleByDefault, boolean active) {
        static DishResponse of(Dish d) {
            return new DishResponse(d.getId(), d.getName(), d.getCategory(), d.getCarbonKgPerServing(),
                    d.getPortionMassG(), d.isEligibleByDefault(), d.isActive());
        }
    }
}
'@

W "$main\catalog\DishService.java" @'
package com.sustainabledining.catalog;

import com.sustainabledining.catalog.DishDtos.DishRequest;
import com.sustainabledining.common.ApiException;
import java.util.List;
import java.util.UUID;
import org.springframework.stereotype.Service;
import org.springframework.transaction.annotation.Transactional;

@Service
@Transactional
public class DishService {
    private final DishRepository repository;

    public DishService(DishRepository repository) {
        this.repository = repository;
    }

    @Transactional(readOnly = true)
    public List<Dish> list(boolean includeInactive) {
        return includeInactive ? repository.findAllByOrderByNameAsc() : repository.findByActiveTrueOrderByNameAsc();
    }

    @Transactional(readOnly = true)
    public Dish get(UUID id) {
        return repository.findById(id).orElseThrow(() -> ApiException.notFound("dish", id));
    }

    public Dish create(DishRequest r) {
        String name = r.name().trim();
        ensureNameFree(name, null);
        return repository.save(new Dish(name, r.category().trim(), r.carbonKgPerServing(), r.portionMassG(),
                r.eligibleByDefault()));
    }

    /** Editing a dish never changes past meals: menus keep their own carbon/mass snapshots. */
    public Dish update(UUID id, DishRequest r) {
        Dish dish = get(id);
        String name = r.name().trim();
        ensureNameFree(name, id);
        dish.update(name, r.category().trim(), r.carbonKgPerServing(), r.portionMassG(), r.eligibleByDefault());
        return dish;
    }

    /** Soft delete: dishes referenced by past menus must stay in the database. */
    public void deactivate(UUID id) {
        get(id).deactivate();
    }

    private void ensureNameFree(String name, UUID self) {
        repository.findByNameIgnoreCase(name)
                .filter(existing -> !existing.getId().equals(self))
                .ifPresent(existing -> { throw ApiException.conflict("DUPLICATE_NAME", "a dish named '" + name + "' already exists"); });
    }
}
'@

W "$main\catalog\DishController.java" @'
package com.sustainabledining.catalog;

import com.sustainabledining.catalog.DishDtos.DishRequest;
import com.sustainabledining.catalog.DishDtos.DishResponse;
import jakarta.validation.Valid;
import java.util.List;
import java.util.UUID;
import org.springframework.http.HttpStatus;
import org.springframework.web.bind.annotation.*;

@RestController
@RequestMapping("/api/dishes")
public class DishController {
    private final DishService service;

    public DishController(DishService service) {
        this.service = service;
    }

    @GetMapping
    public List<DishResponse> list(@RequestParam(defaultValue = "false") boolean includeInactive) {
        return service.list(includeInactive).stream().map(DishResponse::of).toList();
    }

    @GetMapping("/{id}")
    public DishResponse get(@PathVariable UUID id) {
        return DishResponse.of(service.get(id));
    }

    @PostMapping
    @ResponseStatus(HttpStatus.CREATED)
    public DishResponse create(@Valid @RequestBody DishRequest request) {
        return DishResponse.of(service.create(request));
    }

    @PutMapping("/{id}")
    public DishResponse update(@PathVariable UUID id, @Valid @RequestBody DishRequest request) {
        return DishResponse.of(service.update(id, request));
    }

    @DeleteMapping("/{id}")
    @ResponseStatus(HttpStatus.NO_CONTENT)
    public void deactivate(@PathVariable UUID id) {
        service.deactivate(id);
    }
}
'@

# ---------- 3. tests ----------
W "$test\SchemaMigrationTest.java" @'
package com.sustainabledining;

import static org.assertj.core.api.Assertions.assertThat;

import java.util.List;
import org.junit.jupiter.api.Test;
import org.springframework.beans.factory.annotation.Autowired;
import org.springframework.boot.test.context.SpringBootTest;
import org.springframework.jdbc.core.JdbcTemplate;
import org.springframework.test.context.ActiveProfiles;

@SpringBootTest
@ActiveProfiles("test")
class SchemaMigrationTest {
    @Autowired JdbcTemplate jdbc;

    @Test
    void allOperationalTablesExist() {
        List<String> expected = List.of("experiment_config", "dish", "semester", "serving_slot", "meal_period",
                "menu_item", "candidate_layout", "reference_model", "recommendation", "deployment", "observation",
                "item_outcome", "meal_metrics", "safety_event", "cooldown", "forecast");
        List<String> actual = jdbc.queryForList(
                "SELECT table_name FROM information_schema.tables WHERE table_schema = 'public'", String.class);
        assertThat(actual).containsAll(expected);
    }

    @Test
    void groundTruthHasNoTable() {
        List<String> actual = jdbc.queryForList(
                "SELECT table_name FROM information_schema.tables WHERE table_schema = 'public'", String.class);
        assertThat(actual).noneMatch(t -> t.contains("preference") || t.contains("dissatisfaction") || t.contains("oracle"));
    }
}
'@

W "$test\config\ConfigLoaderTest.java" @'
package com.sustainabledining.config;

import static org.assertj.core.api.Assertions.assertThat;

import org.junit.jupiter.api.Test;
import org.springframework.beans.factory.annotation.Autowired;
import org.springframework.boot.test.context.SpringBootTest;
import org.springframework.test.context.ActiveProfiles;

@SpringBootTest
@ActiveProfiles("test")
class ConfigLoaderTest {
    @Autowired ExperimentConfigRepository repository;
    @Autowired ExperimentConfigLoader loader;

    @Test
    void sharedConfigIsLoadedOnceAndMatchesTheFile() throws Exception {
        ExperimentConfig v1 = repository.findByVersion("v1").orElseThrow();
        assertThat(v1.getBody().get("feature_schema_version")).isEqualTo("v1");

        long before = repository.count();
        loader.run(null);                          // running again must not duplicate or fail
        assertThat(repository.count()).isEqualTo(before);
    }
}
'@

W "$test\catalog\DishControllerTest.java" @'
package com.sustainabledining.catalog;

import static org.springframework.test.web.servlet.request.MockMvcRequestBuilders.*;
import static org.springframework.test.web.servlet.result.MockMvcResultMatchers.*;

import com.fasterxml.jackson.databind.JsonNode;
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
@Transactional   // each test rolls back
class DishControllerTest {
    @Autowired MockMvc mvc;
    @Autowired ObjectMapper mapper;

    private String dish(String name, String carbon, String mass) {
        return """
            {"name": "%s", "category": "pulse", "carbonKgPerServing": %s, "portionMassG": %s, "eligibleByDefault": true}
            """.formatted(name, carbon, mass);
    }

    private String create(String name) throws Exception {
        String body = mvc.perform(post("/api/dishes").contentType(MediaType.APPLICATION_JSON).content(dish(name, "0.35", "180")))
                .andExpect(status().isCreated())
                .andReturn().getResponse().getContentAsString();
        JsonNode node = mapper.readTree(body);
        return node.get("id").asText();
    }

    @Test
    void createThenGet() throws Exception {
        String id = create("Dal Tadka");
        mvc.perform(get("/api/dishes/" + id))
                .andExpect(status().isOk())
                .andExpect(jsonPath("$.name").value("Dal Tadka"))
                .andExpect(jsonPath("$.carbonKgPerServing").value(0.35))
                .andExpect(jsonPath("$.active").value(true));
    }

    @Test
    void invalidValuesAreRejectedWithFieldDetails() throws Exception {
        mvc.perform(post("/api/dishes").contentType(MediaType.APPLICATION_JSON).content(dish("", "-1", "0")))
                .andExpect(status().isBadRequest())
                .andExpect(jsonPath("$.error").value("VALIDATION_FAILED"))
                .andExpect(jsonPath("$.details[?(@.field == 'name')]").exists())
                .andExpect(jsonPath("$.details[?(@.field == 'carbonKgPerServing')]").exists())
                .andExpect(jsonPath("$.details[?(@.field == 'portionMassG')]").exists());
    }

    @Test
    void duplicateNameIsAConflictIgnoringCase() throws Exception {
        create("Rajma");
        mvc.perform(post("/api/dishes").contentType(MediaType.APPLICATION_JSON).content(dish("rajma", "0.3", "180")))
                .andExpect(status().isConflict())
                .andExpect(jsonPath("$.error").value("DUPLICATE_NAME"));
    }

    @Test
    void deleteIsSoft() throws Exception {
        String id = create("Upma");
        mvc.perform(delete("/api/dishes/" + id)).andExpect(status().isNoContent());
        mvc.perform(get("/api/dishes"))
                .andExpect(jsonPath("$[?(@.id == '" + id + "')]").doesNotExist());
        mvc.perform(get("/api/dishes").param("includeInactive", "true"))
                .andExpect(jsonPath("$[?(@.id == '" + id + "')].active").value(false));
        mvc.perform(get("/api/dishes/" + id)).andExpect(status().isOk());
    }

    @Test
    void unknownDishIs404() throws Exception {
        mvc.perform(get("/api/dishes/00000000-0000-4000-8000-000000000000"))
                .andExpect(status().isNotFound())
                .andExpect(jsonPath("$.error").value("NOT_FOUND"));
    }
}
'@

Write-Host ""
Write-Host "Done. Now run:  mvn test"
