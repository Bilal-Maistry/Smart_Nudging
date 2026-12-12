# Smart Nudging

### A closed-loop machine learning prototype for sustainable institutional dining

Smart Nudging is a research-oriented software prototype that explores how adaptive food-placement nudges could help reduce plate waste and the carbon footprint of institutional dining.

The project is based on the research paper **“A Closed-Loop Machine Learning Framework for Dynamic Choice Architecture: Self-Correcting Nudges to Reduce Carbon Footprint and Plate Waste in Institutional Dining.”** The idea is to use dining context, menu information and observed meal outcomes to evaluate alternative food-display layouts and inform future recommendations.

> **Research status:** This repository is an evolving prototype. The currently documented completed milestone is **M0: configuration, feature definitions and API contract validation**. Simulator-generated outcomes are synthetic; they are not measurements from a real dining facility or evidence of real-world impact.

---

## Project overview

The system is designed around a feedback loop:

1. **Describe the meal:** provide meal context, attendance information and menu items.
2. **Consider layout alternatives:** represent possible food-placement arrangements as candidate layouts.
3. **Evaluate outcomes:** assess observations such as food waste and carbon-related metrics against the experiment's rules.
4. **Apply safeguards:** validate inputs, enforce policy constraints and check safety conditions.
5. **Inform future recommendations:** use the evaluated information as part of an adaptive decision process.

This is the intended system workflow. The current completed milestone focuses on defining and validating the shared configuration and data contracts needed by the later components.

## What is implemented

The M0 foundation currently includes:

- **Versioned experiment configuration** in `config/experiment_config.v1.json`.
- **A fixed 16-feature schema** in `contracts/feature_schema.v1.json`, defining the context and action features used by the prototype.
- **JSON Schema contracts** for the configuration and five service operations: recommendation, evaluation, reference fitting, forecasting and outcome simulation.
- **Sample request/response payloads** in `contracts/samples/` to demonstrate valid contract examples and safety cases.
- **A contract validator** in `tools/validate_contracts.py`. It checks both JSON structure and additional rules that require semantic validation.
- **A Python test suite** in `python/tests/` covering valid examples and deliberately invalid payloads. The current suite contains 24 tests.

The backend, frontend, Python and simulation-related folders provide the wider project structure. Their presence should not be interpreted as meaning that a complete, production-ready end-to-end system has already been deployed.

## Technology stack

| Component | Technologies |
|---|---|
| Python and validation | Python 3.10+, JSON Schema, NumPy, scikit-learn |
| Python API layer | FastAPI, Uvicorn |
| Backend | Java 17, Spring Boot 3.3.4, Spring Data JPA, PostgreSQL, Flyway |
| Frontend | React 18, Vite 5 |
| Contracts and configuration | JSON Schema, versioned JSON configuration |

## Repository structure

```text
Smart_Nudging/
│
├── backend/                 # Java / Spring Boot backend
├── config/                  # Versioned experiment configuration
├── contracts/               # Feature schema, JSON Schemas and sample payloads
├── frontend/                # React + Vite frontend
├── python/                  # Python components and tests
│   └── tests/                # Contract validation tests
├── results/                 # Project result files and artifacts
├── samples/                 # Sample project resources
├── tools/                   # Validation and development utilities
│
├── .gitignore
├── README.md
└── Smart_Nudging_Paper.pdf  # Research paper associated with the project
```

## Getting started: Python validation

The following steps set up the Python environment and run the contract checks from the repository root.

### 1. Clone the repository

```bash
git clone https://github.com/Bilal-Maistry/Smart_Nudging.git
cd Smart_Nudging
```

### 2. Create and activate a virtual environment

**Windows PowerShell:**

```powershell
py -3.10 -m venv .venv
.\.venv\Scripts\Activate.ps1
```

**Windows Command Prompt:**

```cmd
py -3.10 -m venv .venv
.venv\Scripts\activate.bat
```

**macOS / Linux:**

```bash
python3 -m venv .venv
source .venv/bin/activate
```

### 3. Install Python dependencies

```bash
python -m pip install --upgrade pip
pip install -r python/requirements.txt
```

### 4. Validate the experiment configuration and contracts

```bash
python tools/validate_contracts.py
```

A successful validation ends with:

```text
All contracts valid.
```

### 5. Run the contract tests

```bash
python -m unittest discover -s python/tests -v
```

The current test suite is expected to report **24 tests** passing.

## Frontend

The frontend is built with React and Vite. To install its dependencies and start the development server:

```bash
cd frontend
npm install
npm run dev
```

Use the local address printed by Vite in your terminal to open the development application.

## Backend

The backend uses Java 17, Spring Boot and PostgreSQL. Configure the required database connection for your local environment before attempting to run it. Keep credentials in local environment settings or an untracked secrets file; do not commit passwords, tokens or private connection strings.

## Research paper and simulation note

The research paper associated with this prototype is included in [`Smart_Nudging_Paper.pdf`](Smart_Nudging_Paper.pdf).

Any results generated by the simulator are **synthetic experimental outputs**. They should be clearly distinguished from measurements collected in a real institutional dining environment.

## Current development status

- **M0 — Foundation:** experiment configuration, feature schema, API contracts, sample payloads, validator and contract tests.
- **Further milestones:** implementation and integration of the adaptive decision logic, simulation/evaluation components, backend services and frontend dashboard.

The repository will evolve as these components are implemented and tested.

---

## Author

**Bilal Maistry**  
GitHub: [@Bilal-Maistry](https://github.com/Bilal-Maistry)
