PYTHON ?= python3
NODE ?= node
PORT ?= 8060

.PHONY: test serve

test:
	$(NODE) --check web/app.js
	$(PYTHON) tests/test_project.py

serve:
	$(PYTHON) -m http.server $(PORT) --directory web
