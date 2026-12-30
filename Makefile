# LUFSpot Makefile
# Common development commands for testing and code quality.
#
# Usage:
#   make test          # Run fast unit + integration tests (excludes slow unit tests)
#   make test-fast     # Run only unit tests (no ffmpeg needed)
#   make test-integration  # Run integration tests (needs ffmpeg/mp3rgain)
#   make test-properties   # Run property-based tests (slow)
#   make test-all      # Run everything including slow tests
#   make cov           # Run tests with coverage report
#   make lint          # Run ruff linter
#   make fmt           # Auto-format with ruff
#   make typecheck     # Run mypy type checker
#   make mutate        # Run mutation testing (slow)
#   make check         # Run lint + typecheck + test-fast
#   make install-dev   # Install dev dependencies
#   make clean         # Clean test artifacts
#   make publish-check # Full local publication checks (no upload)
#   make build-release # Build the self-contained app and source companion
#   make verify-release # Verify the relocated release app
#   make package-release # Rebuild and verify versioned local downloads
#   make help          # Show available commands

.PHONY: help test test-fast test-integration test-properties test-all cov lint fmt typecheck mutate check publish-check build-release verify-release package-release install-dev clean

# Default target
help:
	@echo "LUFSpot development commands"
	@echo ""
	@echo "Testing:"
	@echo "  make test              - Run fast unit + integration tests (excludes slow unit tests)"
	@echo "  make test-fast         - Run unit tests only (no audio tools)"
	@echo "  make test-integration  - Run integration tests (needs ffmpeg/mp3rgain)"
	@echo "  make test-properties   - Run Hypothesis property tests (slow)"
	@echo "  make test-all          - Run everything including slow tests"
	@echo "  make cov               - Run tests and generate a coverage report (needs ffmpeg/mp3rgain)"
	@echo ""
	@echo "Code quality:"
	@echo "  make lint              - Run ruff linter"
	@echo "  make fmt               - Auto-format code with ruff"
	@echo "  make typecheck         - Run mypy type checker"
	@echo "  make mutate            - Run mutation testing (slow)"
	@echo ""
	@echo "Combined:"
	@echo "  make check             - lint + typecheck + test-fast"
	@echo "  make publish-check     - full tests, native compile, local app build, whitespace"
	@echo "  make build-release     - build and verify the self-contained Apple Silicon app locally"
	@echo "  make verify-release    - test dist/LUFSpot.app after relocation"
	@echo "  make package-release   - rebuild, ZIP, and verify local downloads (no upload)"
	@echo ""
	@echo "Setup:"
	@echo "  make install-dev       - Install dev dependencies"
	@echo "  make clean             - Clean test artifacts"

# ---------------------------------------------------------------------------
# Testing
# ---------------------------------------------------------------------------

# Fast tests: unit tests only, no external tools needed
PYTHON ?= python3

test-fast:
	$(PYTHON) -m pytest tests/ -m "unit and not slow" -x --tb=short

# Integration tests: require ffmpeg/mp3rgain
test-integration:
	$(PYTHON) -c 'from backend.lufspot_core import find_tools; find_tools()'
	$(PYTHON) -m pytest tests/ -m "integration" -x --tb=short

# Property-based tests (slow)
test-properties:
	$(PYTHON) -m pytest tests/test_properties.py -x -v --tb=short

# All tests including slow
test-all:
	$(PYTHON) -c 'from backend.lufspot_core import find_tools; find_tools()'
	$(PYTHON) -m pytest tests/ -x --tb=short

# Default test: fast unit + integration (including integration stress tests)
test: test-fast test-integration

# Coverage report
cov:
	$(PYTHON) -m pytest tests/ -m "not slow" --cov=backend --cov-report=term-missing --cov-report=html

# ---------------------------------------------------------------------------
# Code Quality
# ---------------------------------------------------------------------------

# Lint with ruff
lint:
	$(PYTHON) -m ruff check backend/ tests/ app/build_release.py app/package_release.py tools/

# Format with ruff
fmt:
	$(PYTHON) -m ruff format backend/ tests/ app/build_release.py app/package_release.py tools/

# Type check with mypy
typecheck:
	$(PYTHON) -m mypy backend/ app/build_release.py app/package_release.py tools/

# Mutation testing (slow - runs tests many times)
mutate:
	$(PYTHON) -m mutmut run
	$(PYTHON) -m mutmut results

# Combined check
check: lint typecheck test-fast

# Local source-publication checks. This builds the existing development app;
# it does not certify a distributable app or upload anything.
publish-check: lint typecheck test-all
	clang -fsyntax-only -mmacosx-version-min=14.0 -fobjc-arc -Wall -Wextra -Werror app/main.m
	bash app/build_app.sh
	git diff --check
	@echo "Local checks passed. Review history, licenses, and packaging before publishing."

build-release:
	$(PYTHON) app/build_release.py

verify-release:
	$(PYTHON) tools/verify_release.py dist/LUFSpot.app --sources dist/LUFSpot-sources.tar.gz

package-release: build-release
	$(PYTHON) -m app.package_release

# ---------------------------------------------------------------------------
# Setup
# ---------------------------------------------------------------------------

install-dev:
	$(PYTHON) -m pip install -e '.[dev]'

# ---------------------------------------------------------------------------
# Cleanup
# ---------------------------------------------------------------------------

clean:
	rm -rf .pytest_cache .hypothesis .mypy_cache .ruff_cache htmlcov mutants
	find backend tests app tools -type d -name "__pycache__" -exec rm -rf {} + 2>/dev/null || true
	find backend tests app tools -type f -name "*.pyc" -delete 2>/dev/null || true
	rm -f .coverage coverage.xml
