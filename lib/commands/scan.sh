#!/usr/bin/env bash

# Scan command implementation

cmd_scan() {
    local show_help=false

    # Parse arguments
    while [[ $# -gt 0 ]]; do
        case $1 in
            -h|--help)
                show_help=true
                shift
                ;;
            *)
                print_error "Unknown option: $1"
                echo "Run 'theodo-scan scan --help' for usage information."
                exit 1
                ;;
        esac
    done

    # Show help if requested
    if [ "$show_help" = true ]; then
        cat << EOF
Usage: theodo-scan scan [options]

Run a security scan using Trivy and generate a CycloneDX SBOM (Software Bill of Materials).

This command:
  1. Scans the current directory for vulnerabilities and dependencies
  2. Detects programming languages and runtimes (Node.js, Python, Ruby, Java, Go, PHP)
  3. Generates an SBOM in CycloneDX format at .theodo/sbom.json
  4. Updates the component name with your project identification
  5. Adds detected languages as framework components in the SBOM
  6. Flags dev-only dependencies with a "theodo:dev" property
  7. Flags libraries with a "theodo:direct" property ("true" for direct
     dependencies and workspaces, "false" for transitive ones, absent when
     the lockfile does not tell)
  8. Reports the vulnerabilities ignored in .trivyignore in a
     "theodo:ignored-cves" metadata property

Options:
    -h, --help          Show this help message

Examples:
    theodo-scan scan

Note: Requires .theodorc file. Run 'theodo-scan init' first.
Required dependencies: trivy, jq

EOF
        exit 0
    fi

    # Validate and load configuration
    if ! validate_theodorc_config; then
        # Config validation failed - run init
        print_warning "Configuration file is missing or invalid."
        print_info "Running init to create/fix configuration..."
        echo ""

        COMMANDS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
        source "$COMMANDS_DIR/init.sh"
        cmd_init

        echo ""
        print_info "Continuing with scan..."
        echo ""

        # Validate again after init
        if ! validate_theodorc_config; then
            print_error "Configuration is still invalid after init."
            exit 1
        fi
    fi

    # Check required dependencies
    check_scan_dependencies

    # Display scan header
    print_header "🔍 Theodo Scan - Security Scan"
    echo ""

    # Define output paths
    SBOM_DIR=".theodo"
    SBOM_FILE="${SBOM_DIR}/sbom.json"
    SBOM_PROD_FILE="${SBOM_DIR}/sbom.prod.json"
    PACKAGES_FILE="${SBOM_DIR}/packages.json"

    # Create .theodo directory if it doesn't exist
    if [ ! -d "$SBOM_DIR" ]; then
        mkdir -p "$SBOM_DIR"
        print_info "Created directory: $SBOM_DIR"
    fi

    # Run Trivy scan (production dependencies only, used to identify dev-only deps)
    print_info "Running Trivy scan (production dependencies)..."
    echo ""

    if ! trivy fs --format cyclonedx -o "${SBOM_PROD_FILE}" .; then
        print_error "Trivy scan failed (production dependencies)"
        exit 1
    fi

    echo ""

    # Run Trivy scan (all dependencies including dev)
    print_info "Running Trivy scan (all dependencies including dev)..."
    echo ""

    if ! trivy fs --include-dev-deps --format cyclonedx -o "${SBOM_FILE}" .; then
        print_error "Trivy scan failed"
        exit 1
    fi

    echo ""

    # Run Trivy package listing (JSON report exposes the direct/indirect relationship, the SBOM does not)
    print_info "Running Trivy package listing (direct dependencies)..."
    echo ""

    if ! trivy fs --scanners "" --include-dev-deps --list-all-pkgs --format json -o "${PACKAGES_FILE}" .; then
        print_error "Trivy package listing failed"
        exit 1
    fi

    echo ""

    # Language-specific packages Trivy leaves out (see lib/utils/sbom/)
    add_pipenv_develop_packages "${SBOM_FILE}"
    add_maven_test_dependencies "${SBOM_FILE}" "${PACKAGES_FILE}"

    # Flag dev-only components (present in full SBOM but not in production SBOM)
    print_info "Flagging dev-only dependencies..."

    # Compared by purl: components listed by several lockfiles, and lockfile components,
    # get a random UUID bom-ref that differs between the two runs.
    # The production SBOM is read with --slurpfile, never passed as an argument: on a large
    # project the purl list exceeds Linux's per-argument limit (MAX_ARG_STRLEN, 128 KiB)
    # and jq fails with "Argument list too long".
    if ! jq --slurpfile prodSbom "${SBOM_PROD_FILE}" '
        ([$prodSbom[0].components[]?.purl // empty] | unique | map({(.): true}) | add // {}) as $prod
        | .components |= map(
            if .purl == null or $prod[.purl] then
                .
            else
                .properties = ((.properties // []) + [{"name": "theodo:dev", "value": "true"}])
            end
        )
    ' "${SBOM_FILE}" > "${SBOM_FILE}.tmp"; then
        print_error "Failed to flag dev-only dependencies"
        exit 1
    fi

    mv "${SBOM_FILE}.tmp" "${SBOM_FILE}"
    rm -f "${SBOM_PROD_FILE}"

    echo ""

    # Flag every library component as direct or not
    print_info "Flagging direct dependencies..."

    # Trivy reports npm workspaces as direct dependencies of the root and their own
    # dependencies as indirect: their dependencies are flagged as direct below
    NPM_WORKSPACES=$(list_npm_workspaces "${PACKAGES_FILE}")

    # Direct = direct or workspace packages, plus dependencies declared by a workspace.
    # Lockfiles without a dependency graph (requirements.txt, Pipfile.lock, gradle.lockfile)
    # report no relationship: those packages are left unflagged rather than flagged "false".
    # Result: {purl: "true" | "false"}, purls with an unknown relationship are absent.
    # Written to a file and read back with --slurpfile, for the same per-argument limit
    # as the dev-only flags above.
    DIRECT_FLAGS_FILE="${SBOM_DIR}/direct-flags.json"
    if ! jq --argjson npmWorkspaces "${NPM_WORKSPACES}" '[
        .Results[]?
        | .Target as $target
        | (.Packages // []) as $packages
        | ($npmWorkspaces[$target] // []) as $workspaceNames
        | ($packages
            | map(select(.Relationship == "workspace" or (.Name as $n | $workspaceNames | index($n))))
            | map(.DependsOn // []) | add // []
          ) as $workspaceDeps
        | $packages[]
        | select(.Identifier.PURL != null)
        | {
            purl: .Identifier.PURL,
            flag: (
                if .Relationship == "direct" or .Relationship == "workspace"
                    or (.ID as $id | $workspaceDeps | index($id)) then "true"
                elif .Relationship == "root" or .Relationship == "indirect" then "false"
                else "unknown"
                end
            )
          }
    ]
    | group_by(.purl)
    | map({
        key: .[0].purl,
        value: (map(.flag) | if index("true") then "true" elif index("unknown") then null else "false" end)
      })
    | map(select(.value != null))
    | from_entries' "${PACKAGES_FILE}" > "${DIRECT_FLAGS_FILE}"; then
        print_error "Failed to compute direct dependencies"
        exit 1
    fi

    if ! jq --slurpfile directFlags "${DIRECT_FLAGS_FILE}" '
        $directFlags[0] as $flags
        | .components |= map(
            if .type == "library" and .purl != null and $flags[.purl] != null then
                .properties = ((.properties // []) + [{"name": "theodo:direct", "value": $flags[.purl]}])
            else
                .
            end
        )
    ' "${SBOM_FILE}" > "${SBOM_FILE}.tmp"; then
        print_error "Failed to flag direct dependencies"
        exit 1
    fi

    mv "${SBOM_FILE}.tmp" "${SBOM_FILE}"
    rm -f "${PACKAGES_FILE}" "${DIRECT_FLAGS_FILE}"

    echo ""

    # Modify SBOM component name and add metadata properties
    COMPONENT_NAME="${THEODO_SCAN_ORG}-${THEODO_SCAN_PROJECT}-${THEODO_SCAN_COMPONENT}"
    print_info "Updating SBOM metadata..."
    print_info "  - Component name: $COMPONENT_NAME"
    print_info "  - Organization: $THEODO_SCAN_ORG"
    print_info "  - Project: $THEODO_SCAN_PROJECT"
    print_info "  - Component: $THEODO_SCAN_COMPONENT"

    # Report the vulnerabilities ignored in .trivyignore: [{id, exp, reason}], exp and reason
    # null when absent. The reason is the comment block right above the entry (shared by
    # consecutive entries, reset by a blank line). Always written, even as [], so that a
    # consumer tells "no ignores" from an SBOM produced before this property existed.
    IGNORED_CVES="[]"
    if [ -f ".trivyignore" ]; then
        if ! IGNORED_CVES=$(jq -R -n '
            reduce (inputs | gsub("^\\s+|\\s+$"; "")) as $line (
                {entries: [], reason: [], afterEntry: false};
                if $line == "" then
                    .reason = [] | .afterEntry = false
                elif $line | startswith("#") then
                    (if .afterEntry then .reason = [] else . end)
                    | .reason += [$line | ltrimstr("#") | gsub("^\\s+"; "")]
                    | .afterEntry = false
                else
                    [$line | splits("\\s+")] as $fields
                    | .entries += [{
                        id: $fields[0],
                        exp: ([$fields[1:][] | select(startswith("exp:")) | ltrimstr("exp:")] | first),
                        reason: (.reason | map(select(. != "")) | if length == 0 then null else join("\n") end)
                      }]
                    | .afterEntry = true
                end
            )
            | .entries' .trivyignore); then
            print_error "Failed to read .trivyignore"
            exit 1
        fi
    fi
    print_info "  - Ignored vulnerabilities: $(jq length <<< "${IGNORED_CVES}")"

    if ! jq --arg name "${COMPONENT_NAME}" \
            --arg org "${THEODO_SCAN_ORG}" \
            --arg project "${THEODO_SCAN_PROJECT}" \
            --arg component "${THEODO_SCAN_COMPONENT}" \
            --argjson ignoredCves "${IGNORED_CVES}" '
        .metadata.component.name = $name |
        .metadata.properties = (.metadata.properties // []) |
        .metadata.properties += [
            {"name": "theodo:org", "value": $org},
            {"name": "theodo:project", "value": $project},
            {"name": "theodo:component", "value": $component},
            {"name": "theodo:ignored-cves", "value": ($ignoredCves | tojson)}
        ]
    ' "${SBOM_FILE}" > "${SBOM_FILE}.tmp"; then
        print_error "Failed to update SBOM metadata"
        exit 1
    fi

    mv "${SBOM_FILE}.tmp" "${SBOM_FILE}"

    # Detect and add programming languages as framework components
    echo ""
    print_info "Detecting programming languages..."

    DETECTED_LANGUAGES=$(detect_project_languages)

    if [ -n "$DETECTED_LANGUAGES" ] && [ "$DETECTED_LANGUAGES" != "[]" ]; then
        print_info "Adding detected languages to SBOM..."

        if ! jq --argjson languages "${DETECTED_LANGUAGES}" '
            # Add language components to the components array
            .components = ((.components // []) + $languages) |

            # Add language bom-refs to main component dependencies
            .dependencies[0].dependsOn = (
                (.dependencies[0].dependsOn // []) +
                ($languages | map(."bom-ref"))
            )
        ' "${SBOM_FILE}" > "${SBOM_FILE}.tmp"; then
            print_error "Failed to add language components to SBOM"
            exit 1
        fi

        mv "${SBOM_FILE}.tmp" "${SBOM_FILE}"
        print_success "Language detection complete"
    else
        print_info "No languages detected"
    fi

    # Display success message
    echo ""
    print_success "SBOM generated successfully!"
    print_info "SBOM saved to: ${SBOM_FILE}"
    echo ""
}

