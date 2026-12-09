# odatalib — build + regression suite.
#
# Requires a Genero toolchain on PATH (FGLDIR set; fglcomp/fglrun available).
#   make compile   compile the library modules to .42m
#   make test      compile lib + helpers + the assert suite and run it (SQLite,
#                  in-memory — no external database). Non-zero exit on failure.
#   make test-portability
#                  compile + run the cross-engine portability suite against a
#                  LIVE database. Select the target with env vars, e.g.:
#                    FGLPROFILE=/opt/fourjs/dbfiles/fglprofile.ora \
#                    ODATA_DB=adventureworks ODATA_CONFIG=adventureworks.odata \
#                    ODATA_SCHEMA=aw make test-portability
#   make test-differential
#                  run a batch of OData requests (tests/diff) through the library
#                  against a LIVE database and print every result row. Run it once
#                  per engine and diff the two outputs; see tests/diff/README.md.
#                    FGLPROFILE=$PWD/examples/fglprofile.informix ODATA_DB=adventureworks \
#                    make test-differential > informix.txt
#   make clean     remove all .42m
#
# The richer PostgreSQL suite (examples/PgSmokeTest) is run manually; see README.

# ODataSqlWriter reads sqlca.sqlerrd (the generated key and the affected-row
# count; there is no standard API for either). Genero 5 flags that under -Wstdsql
# (-8059, "vendor proprietary SQL syntax"), so that one module is built with
# -Wno-stdsql. Every other warning stays on for it.
LIB_DIR  := com/fourjs/odatalib
LIB_MODS := ODataTypes ODataError ODataAuth ODataConfig ODataQuery \
            ODataSerializer ODataSqlProvider ODataFunctionProvider \
            ODataPayload ODataSqlWriter ODataWrite ODataExpand \
            ODataProvider ODataService
EX_MODS  := NorthwindFunctions NorthwindCreate NorthwindRules

# Library + example helpers + tests must all resolve via FGLLDPATH.
export FGLLDPATH := $(CURDIR):$(CURDIR)/examples:$(CURDIR)/tests

ODATA_CONFIG ?= adventureworks.odata
ODATA_DB     ?= adventureworks
ODATA_SCHEMA ?= aw

# test-differential: the .odata config and the cases file (absolute paths, since the
# run happens from examples/). tests/diff/ has the ones the README describes.
ODATA_DIFF_CONFIG ?= $(CURDIR)/tests/diff/aw-extended.odata
ODATA_DIFF_CASES  ?= $(CURDIR)/tests/diff/cases.txt

.PHONY: all compile examples test test-portability test-differential clean

all: compile

compile:
	@for m in $(LIB_MODS); do \
	    echo "  fglcomp $$m"; \
	    case $$m in ODataSqlWriter) w="-Wno-stdsql";; *) w="";; esac; \
	    fglcomp -M -Wall $$w $(LIB_DIR)/$$m.4gl || exit 1; \
	done
	@echo "library compiled."

examples: compile
	@for m in $(EX_MODS); do \
	    echo "  fglcomp examples/$$m"; \
	    ( cd examples && fglcomp -M $$m.4gl ) || exit 1; \
	done

test: examples
	@# -Wno-unused-parameter: a write callback must be declared with the parameter
	@# "req" (T_ODataWriteFunc) even when it does not read it. -Wno-stdsql: Genero 5
	@# flags sqlca.sqlerrd (the generated key an EXECUTE callback reads).
	@( cd tests && W="-Wall -Werror -Wno-unused-parameter -Wno-stdsql" \
	    && fglcomp -M $$W WriteTestHooks.4gl && fglcomp -M $$W WriteTestRules.4gl \
	    && fglcomp -M $$W odata_test.4gl && fglcomp -M $$W write_test.4gl ) || exit 1
	@echo "running regression suite (in-memory SQLite)..."
	@cd examples && FGLGUI=0 TERM=xterm fglrun ../tests/odata_test.42m
	@echo "running write suite (in-memory SQLite)..."
	@cd examples && FGLGUI=0 TERM=xterm fglrun ../tests/write_test.42m

test-portability: examples
	@( cd tests && fglcomp -M portability_test.4gl ) || exit 1
	@echo "running portability suite (schema=$(ODATA_SCHEMA) db=$(ODATA_DB))..."
	@cd examples && ODATA_TEST_CONFIG=$(ODATA_CONFIG) ODATA_DB=$(ODATA_DB) \
	    ODATA_SCHEMA=$(ODATA_SCHEMA) FGLGUI=0 TERM=xterm \
	    fglrun ../tests/portability_test.42m

# Build output goes to stderr so that stdout is only the harness output and can be redirected.
test-differential:
	@$(MAKE) --no-print-directory compile >&2
	@( cd tests && fglcomp -M -Wall -Werror ODataDiff.4gl ) >&2 || exit 1
	@cd examples && FGLGUI=0 TERM=xterm \
	    fglrun ../tests/ODataDiff.42m $(ODATA_DB) $(ODATA_DIFF_CONFIG) $(ODATA_DIFF_CASES)

clean:
	@find . -name '*.42m' -delete
	@echo "cleaned."
