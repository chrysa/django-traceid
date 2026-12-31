# makefile-tier: lib
.DEFAULT_GOAL := help

MATRIX_PYTHON ?= 3.13 3.14
MATRIX_DJANGO ?= 5.2 6.0

.PHONY: help install dev test test-cov lint format typecheck docker-test docker-test-matrix build lock lock-check pre-commit clean

help: ## Show available targets
	@grep -E '^[a-zA-Z_-]+:.*##' $(MAKEFILE_LIST) | \
		awk 'BEGIN{FS=":.*##"}{printf "  %-20s %s\n", $$1, $$2}'

install: ## Install dev dependencies (uv, locked)
	uv sync --locked --extra dev

dev: install ## Alias for install (no separate dev server)

test: ## Run unit tests
	uv run --locked pytest

test-cov: ## Run tests with coverage
	uv run --locked pytest --cov=django_traceid --cov-report=term-missing --cov-report=xml

lint: ## Run ruff linter
	uv run --locked ruff check .

format: ## Auto-format code
	uv run --locked ruff format .
	uv run --locked ruff check --fix .

typecheck: ## Run mypy type checking (Docker)
	docker build -f Dockerfile.typecheck -t django-traceid-typecheck .
	docker run --rm django-traceid-typecheck

docker-test: ## Run tests in Docker (CI-compatible)
	@# Coverage is written by the non-root test user into the bind-mounted
	@# reports/ directory (created here, owned by the host user whose uid/gid
	@# the image is built with), then copied to ./coverage.xml for SonarCloud.
	@# No -t is allocated, so this also runs in CI / non-interactive contexts.
	@mkdir -p reports
	@rm -f reports/coverage.xml coverage.xml
	docker build -f Dockerfile.test --build-arg UID=$$(id -u) --build-arg GID=$$(id -g) -t django-traceid-test .
	docker run --rm -v "$(PWD)/reports:/app/reports" django-traceid-test
	cp reports/coverage.xml coverage.xml

docker-test-matrix: ## Run tests in Docker across Python x Django (override MATRIX_PYTHON / MATRIX_DJANGO)
	@fail=0; for py in $(MATRIX_PYTHON); do for dj in $(MATRIX_DJANGO); do \
		echo "=== Python $$py / Django $$dj ==="; \
		mkdir -p reports; rm -f reports/coverage.xml; \
		docker build -q -f Dockerfile.test --build-arg UID=$$(id -u) --build-arg GID=$$(id -g) --build-arg PYTHON_VERSION=$$py --build-arg DJANGO_VERSION=$$dj -t django-traceid-test:$$py-$$dj . >/dev/null \
		&& docker run --rm -v "$(PWD)/reports:/app/reports" django-traceid-test:$$py-$$dj || fail=1; \
	done; done; exit $$fail

build: ## Build wheel distribution package
	uv build

lock: ## Refresh uv.lock after editing pyproject.toml
	uv lock

lock-check: ## Fail if uv.lock is out of date with pyproject.toml
	uv lock --check

pre-commit: ## Run all pre-commit checks
	pre-commit run --all-files

clean: ## Remove build artifacts
	rm -rf build dist *.egg-info .pytest_cache .ruff_cache .mypy_cache .coverage
	find . -type d -name __pycache__ -exec rm -rf {} +

.PHONY: ci
ci: lock-check lint typecheck test  ## CI: run all checks (lock-check + lint + typecheck + test)
