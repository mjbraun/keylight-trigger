#!/bin/bash
#
# elgato-light.sh - Automatic Elgato Key Light control based on camera state
#
# Automatically turns your Elgato Key Light on when your Mac's camera activates
# and off when it deactivates. No external dependencies required.
#
# Usage:
#   ./elgato-light.sh discover     - Find Elgato lights on your network
#   ./elgato-light.sh test         - Test connection to configured light
#   ./elgato-light.sh on           - Turn light on
#   ./elgato-light.sh off          - Turn light off
#   ./elgato-light.sh status       - Get current light status
#   ./elgato-light.sh install      - Install LaunchAgent for auto-control
#   ./elgato-light.sh uninstall    - Remove LaunchAgent
#   ./elgato-light.sh monitor      - Run the camera monitor (used by LaunchAgent)
#

set -euo pipefail

# =============================================================================
# CONFIGURATION - Edit these values to match your setup
# =============================================================================

# Your light's hostname (run './elgato-light.sh discover' to find it)
# Leave empty for auto-discovery (slower but convenient)
LIGHT_HOST=""

# Light settings when turning on
BRIGHTNESS=43        # 0-100
TEMPERATURE=290      # 143 (warm) to 344 (cool), in mireds

# Retry settings for network requests
MAX_RETRIES=3
RETRY_DELAY=1

# =============================================================================
# END CONFIGURATION
# =============================================================================

SCRIPT_PATH="$(cd "$(dirname "$0")" && pwd)/$(basename "$0")"
PLIST_NAME="com.local.elgato-camera-light"
PLIST_PATH="$HOME/Library/LaunchAgents/${PLIST_NAME}.plist"
LOG_FILE="/tmp/elgato-light.log"
LIGHT_PORT=9123

log() {
    echo "[$(date '+%Y-%m-%d %H:%M:%S')] $*" | tee -a "$LOG_FILE"
}

log_quiet() {
    echo "[$(date '+%Y-%m-%d %H:%M:%S')] $*" >> "$LOG_FILE"
}

die() {
    echo "Error: $*" >&2
    exit 1
}

# Run a command with a timeout (macOS compatible)
run_with_timeout() {
    local secs=$1
    shift
    # Run command in background, kill after timeout
    "$@" &
    local pid=$!
    (sleep "$secs" && kill "$pid" 2>/dev/null) &
    local killer=$!
    wait "$pid" 2>/dev/null
    kill "$killer" 2>/dev/null
    wait "$killer" 2>/dev/null
}

# Discover Elgato lights on the network using dns-sd
discover_lights() {
    local timeout_secs=${1:-5}
    local found_lights=""

    echo "Searching for Elgato lights (${timeout_secs}s timeout)..."

    # Method 1: Use dns-sd to browse for Elgato lights (_elg._tcp service)
    # dns-sd runs continuously, so we capture output in background and kill after timeout
    echo "Trying service browse..."
    local tmpfile="/tmp/elgato-dnssd-$$"

    # dns-sd outputs to stdout - need to capture properly
    (dns-sd -B _elg._tcp local 2>&1) > "$tmpfile" &
    local dnssd_pid=$!
    sleep "$timeout_secs"
    kill "$dnssd_pid" 2>/dev/null || true
    wait "$dnssd_pid" 2>/dev/null || true

    if [[ -s "$tmpfile" ]]; then
        while IFS= read -r line; do
            # Match lines like: 15:12:14.670  Add  2  14 local.  _elg._tcp.  Elgato Key Light Air 664D
            # Format: Timestamp  Add  Flags  if  Domain  ServiceType  InstanceName
            if [[ "$line" =~ Add[[:space:]]+[0-9]+[[:space:]]+[0-9]+[[:space:]]+local\.[[:space:]]+_elg\._tcp\.[[:space:]]+(.+)$ ]]; then
                local name="${BASH_REMATCH[1]}"
                name=$(echo "$name" | xargs)  # trim whitespace
                if [[ -n "$name" ]]; then
                    # Resolve the service instance to get hostname
                    local resolve_file="/tmp/elgato-resolve-$$"
                    (dns-sd -L "$name" _elg._tcp local 2>&1) > "$resolve_file" &
                    local resolve_pid=$!
                    sleep 2
                    kill "$resolve_pid" 2>/dev/null || true
                    wait "$resolve_pid" 2>/dev/null || true

                    if [[ -s "$resolve_file" ]]; then
                        # Look for "can be reached at hostname.local.:port" pattern
                        local hostname
                        hostname=$(grep -o 'can be reached at [^ ]*' "$resolve_file" | head -1 | sed 's/can be reached at //' | sed 's/:.*$//' | sed 's/\.$//')
                        if [[ -z "$hostname" ]]; then
                            # Fallback: look for any .local hostname
                            hostname=$(grep -o '[a-zA-Z0-9_-]*\.local' "$resolve_file" | head -1)
                        fi
                        [[ -n "$hostname" ]] && found_lights="${found_lights}${hostname}"$'\n'
                        rm -f "$resolve_file"
                    fi
                fi
            fi
        done < "$tmpfile"
        rm -f "$tmpfile"
    fi

    # Method 2: Try direct mDNS query using dns-sd -Q for PTR records
    if [[ -z "$found_lights" ]]; then
        echo "Trying PTR query..."
        tmpfile="/tmp/elgato-ptr-$$"
        dns-sd -Q _elg._tcp.local PTR > "$tmpfile" 2>/dev/null &
        dnssd_pid=$!
        sleep 3
        kill "$dnssd_pid" 2>/dev/null || true
        wait "$dnssd_pid" 2>/dev/null || true

        if [[ -f "$tmpfile" ]]; then
            while IFS= read -r line; do
                # Look for PTR records pointing to service instances
                if [[ "$line" =~ ([a-zA-Z0-9._-]+)\._elg\._tcp\.local ]]; then
                    local instance="${BASH_REMATCH[1]}"
                    # Try to resolve this instance
                    local resolve_file="/tmp/elgato-resolve2-$$"
                    dns-sd -L "$instance" _elg._tcp local > "$resolve_file" 2>/dev/null &
                    local resolve_pid=$!
                    sleep 2
                    kill "$resolve_pid" 2>/dev/null || true
                    wait "$resolve_pid" 2>/dev/null || true

                    if [[ -f "$resolve_file" ]]; then
                        local hostname
                        hostname=$(grep -o '[a-zA-Z0-9_-]*\.local\.' "$resolve_file" | head -1 | sed 's/\.$//')
                        [[ -n "$hostname" ]] && found_lights="${found_lights}${hostname}"$'\n'
                        rm -f "$resolve_file"
                    fi
                fi
            done < "$tmpfile"
            rm -f "$tmpfile"
        fi
    fi

    # Method 3: Scan common ports on local subnet for Elgato API
    if [[ -z "$found_lights" ]]; then
        echo "Trying network scan on port ${LIGHT_PORT}..."
        # Get local IP and subnet - try multiple interfaces
        local local_ip
        local_ip=$(ipconfig getifaddr en0 2>/dev/null || true)
        [[ -z "$local_ip" ]] && local_ip=$(ipconfig getifaddr en1 2>/dev/null || true)
        [[ -z "$local_ip" ]] && local_ip=$(route get default 2>/dev/null | grep interface | awk '{print $2}' | xargs ipconfig getifaddr 2>/dev/null || true)

        if [[ -n "$local_ip" && "$local_ip" =~ ^([0-9]+\.[0-9]+\.[0-9]+)\.[0-9]+$ ]]; then
            local subnet="${BASH_REMATCH[1]}"
            local scan_results="/tmp/elgato-scan-$$"
            : > "$scan_results"

            # Parallel scan using background jobs (check ~50 at a time for speed)
            for i in {1..254}; do
                local ip="${subnet}.${i}"
                (
                    if curl -s --connect-timeout 0.3 --max-time 0.5 "http://${ip}:${LIGHT_PORT}/elgato/accessory-info" >/dev/null 2>&1; then
                        # Found something! Try to get its mDNS name
                        local mdns_name
                        mdns_name=$(dig +short -x "$ip" @224.0.0.251 -p 5353 2>/dev/null | head -1 | sed 's/\.$//')
                        if [[ -n "$mdns_name" ]]; then
                            echo "$mdns_name" >> "$scan_results"
                        else
                            echo "$ip" >> "$scan_results"
                        fi
                    fi
                ) &
                # Limit concurrent jobs
                if (( i % 50 == 0 )); then
                    wait
                fi
            done
            wait

            if [[ -s "$scan_results" ]]; then
                found_lights=$(cat "$scan_results")
            fi
            rm -f "$scan_results"
        fi
    fi

    # Remove duplicates and empty lines
    found_lights=$(echo "$found_lights" | grep -v '^$' | sort -u)

    if [[ -z "$found_lights" ]]; then
        echo ""
        echo "No Elgato lights found on the network."
        echo ""
        echo "Troubleshooting tips:"
        echo "  1. Ensure your light is powered on and connected to the same network"
        echo "  2. Try the Elgato Control Center app to verify connectivity"
        echo "  3. Manually find the IP in Control Center, then run:"
        echo "     dig -x <IP> @224.0.0.251 -p 5353"
        echo "  4. Or just set LIGHT_HOST to the IP address directly in this script"
        return 1
    fi

    local light_count
    light_count=$(echo "$found_lights" | wc -l | xargs)
    echo ""
    echo "Found ${light_count} light(s):"

    local first_light=""
    while IFS= read -r light; do
        [[ -z "$light" ]] && continue
        [[ -z "$first_light" ]] && first_light="$light"
        echo "  - $light"
        # Try to get more info
        if curl -s --connect-timeout 2 "http://${light}:${LIGHT_PORT}/elgato/accessory-info" >/dev/null 2>&1; then
            local info
            info=$(curl -s --connect-timeout 2 "http://${light}:${LIGHT_PORT}/elgato/accessory-info" 2>/dev/null || echo "{}")
            local display_name
            display_name=$(echo "$info" | grep -o '"displayName"[[:space:]]*:[[:space:]]*"[^"]*"' | cut -d'"' -f4)
            [[ -n "$display_name" ]] && echo "    Display name: $display_name"
        fi
    done <<< "$found_lights"

    echo ""
    echo "To use a specific light, edit LIGHT_HOST in this script:"
    echo "  LIGHT_HOST=\"${first_light}\""

    # Return the first light found for auto-discovery
    echo "$first_light"
}

# Get the light hostname (configured or auto-discovered)
get_light_host() {
    if [[ -n "$LIGHT_HOST" ]]; then
        echo "$LIGHT_HOST"
        return 0
    fi

    # Auto-discover (cache result for this session)
    local cache_file="/tmp/elgato-light-host.cache"
    local cache_max_age=300  # 5 minutes

    if [[ -f "$cache_file" ]]; then
        local cache_age=$(($(date +%s) - $(stat -f %m "$cache_file")))
        if [[ $cache_age -lt $cache_max_age ]]; then
            cat "$cache_file"
            return 0
        fi
    fi

    # Discover and cache
    local host
    host=$(discover_lights 3 2>/dev/null | tail -1)
    if [[ -n "$host" && "$host" =~ \.local$ ]]; then
        echo "$host" > "$cache_file"
        echo "$host"
        return 0
    fi

    return 1
}

# Send a command to the light with retries
light_request() {
    local method="$1"
    local endpoint="$2"
    local data="${3:-}"

    local host
    host=$(get_light_host) || die "Could not find Elgato light. Run '$0 discover' or set LIGHT_HOST in script."

    local url="http://${host}:${LIGHT_PORT}${endpoint}"
    local attempt=1

    while [[ $attempt -le $MAX_RETRIES ]]; do
        local response
        local http_code

        if [[ -n "$data" ]]; then
            response=$(curl -s -w "\n%{http_code}" -X "$method" \
                --connect-timeout 5 \
                --max-time 10 \
                -H "Content-Type: application/json" \
                -d "$data" \
                "$url" 2>/dev/null) || true
        else
            response=$(curl -s -w "\n%{http_code}" -X "$method" \
                --connect-timeout 5 \
                --max-time 10 \
                "$url" 2>/dev/null) || true
        fi

        http_code=$(echo "$response" | tail -1)
        response=$(echo "$response" | sed '$d')

        if [[ "$http_code" =~ ^2[0-9][0-9]$ ]]; then
            echo "$response"
            return 0
        fi

        log_quiet "Request failed (attempt $attempt/$MAX_RETRIES): HTTP $http_code"
        ((attempt++))
        [[ $attempt -le $MAX_RETRIES ]] && sleep "$RETRY_DELAY"
    done

    log "Failed to reach light at $url after $MAX_RETRIES attempts"
    return 1
}

# Turn light on or off
set_light() {
    local state="$1"  # "on" or "off"
    local on_value=0

    [[ "$state" == "on" ]] && on_value=1

    local data
    data=$(cat <<EOF
{"lights":[{"brightness":${BRIGHTNESS},"temperature":${TEMPERATURE},"on":${on_value}}],"numberOfLights":1}
EOF
)

    if light_request "PUT" "/elgato/lights" "$data" >/dev/null; then
        log "Light turned $state"
        return 0
    else
        log "Failed to turn light $state"
        return 1
    fi
}

# Get light status
get_status() {
    local response
    response=$(light_request "GET" "/elgato/lights") || return 1

    echo "Light status:"
    echo "$response" | python3 -m json.tool 2>/dev/null || echo "$response"
}

# Test connection to the light
test_connection() {
    echo "Testing connection to Elgato light..."

    local host
    if ! host=$(get_light_host); then
        echo "FAILED: Could not find light"
        return 1
    fi

    echo "Found light: $host"

    # Test accessory info endpoint
    echo -n "Testing API connection... "
    if light_request "GET" "/elgato/accessory-info" >/dev/null 2>&1; then
        echo "OK"
    else
        echo "FAILED"
        return 1
    fi

    # Test light control endpoint
    echo -n "Testing light control... "
    if light_request "GET" "/elgato/lights" >/dev/null 2>&1; then
        echo "OK"
    else
        echo "FAILED"
        return 1
    fi

    echo ""
    echo "All tests passed! Ready to install."
    get_status
}

# Monitor camera state and control light
monitor_camera() {
    log "Starting camera monitor..."

    # Stream system logs for camera power state changes
    # Note: Must use /usr/bin/log to avoid conflict with our log() function
    /usr/bin/log stream --predicate 'subsystem contains "com.apple.UVCExtension" and composedMessage contains "Post PowerLog"' 2>/dev/null | \
    while IFS= read -r line; do
        # Extract power state from log line
        # Looking for: "VDCAssistant_Power_State" = On  or  "VDCAssistant_Power_State" = Off
        if [[ "$line" =~ \"VDCAssistant_Power_State\"[[:space:]]*=[[:space:]]*([A-Za-z]+) ]]; then
            local state="${BASH_REMATCH[1]}"
            state=$(echo "$state" | tr '[:upper:]' '[:lower:]')

            log_quiet "Camera power state changed: $state"

            case "$state" in
                on)
                    set_light on
                    ;;
                off)
                    set_light off
                    ;;
                *)
                    log_quiet "Unknown power state: $state"
                    ;;
            esac
        fi
    done
}

# Generate the LaunchAgent plist
generate_plist() {
    cat <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>${PLIST_NAME}</string>
    <key>ServiceDescription</key>
    <string>Elgato Key Light camera sync</string>
    <key>ProgramArguments</key>
    <array>
        <string>${SCRIPT_PATH}</string>
        <string>monitor</string>
    </array>
    <key>RunAtLoad</key>
    <true/>
    <key>KeepAlive</key>
    <true/>
    <key>StandardOutPath</key>
    <string>/tmp/elgato-light-stdout.log</string>
    <key>StandardErrorPath</key>
    <string>/tmp/elgato-light-stderr.log</string>
    <key>ThrottleInterval</key>
    <integer>5</integer>
</dict>
</plist>
EOF
}

# Check if script is in a macOS protected location (requires Gatekeeper approval)
check_gatekeeper() {
    local script_dir
    script_dir=$(dirname "$SCRIPT_PATH")

    # Protected locations that require special permissions for LaunchAgents
    local protected_paths=("$HOME/Desktop" "$HOME/Downloads" "$HOME/Documents")

    for protected in "${protected_paths[@]}"; do
        if [[ "$script_dir" == "$protected"* ]]; then
            return 0  # Is in protected location
        fi
    done
    return 1  # Not in protected location
}

# Remove quarantine attribute from script
remove_quarantine() {
    if xattr -l "$SCRIPT_PATH" 2>/dev/null | grep -q "com.apple.quarantine"; then
        echo "Removing quarantine attribute..."
        xattr -d com.apple.quarantine "$SCRIPT_PATH" 2>/dev/null || true
    fi
}

# Install the LaunchAgent
install_agent() {
    echo "Installing Elgato Light camera sync..."

    # Test connection first
    echo ""
    if ! test_connection; then
        echo ""
        echo "Cannot proceed with installation - light connection failed."
        echo "Please fix the connection issue and try again."
        return 1
    fi

    echo ""

    # Remove quarantine attribute (in case downloaded from internet)
    remove_quarantine

    # Check for macOS security restrictions
    # LaunchAgents cannot execute scripts from Desktop/Downloads/Documents
    # due to TCC (Transparency, Consent, and Control) restrictions
    if check_gatekeeper; then
        echo ""
        echo "WARNING: Script is in a macOS protected location."
        echo ""
        echo "LaunchAgents cannot execute scripts from Desktop, Downloads, or Documents"
        echo "due to macOS security restrictions (TCC/Gatekeeper)."
        echo ""
        echo "The script will be copied to ~/.local/bin/ for installation."
        echo ""

        # Create ~/.local/bin if needed
        local install_dir="$HOME/.local/bin"
        mkdir -p "$install_dir"

        # Copy script to safe location
        local new_script_path="$install_dir/elgato-light.sh"
        cp "$SCRIPT_PATH" "$new_script_path"
        chmod +x "$new_script_path"

        # Update SCRIPT_PATH for the plist generation
        SCRIPT_PATH="$new_script_path"

        echo "Copied to: $SCRIPT_PATH"
        echo ""
    fi

    # Unload existing agent if present
    if [[ -f "$PLIST_PATH" ]]; then
        echo "Removing existing installation..."
        launchctl unload "$PLIST_PATH" 2>/dev/null || true
    fi

    # Create LaunchAgents directory if needed
    mkdir -p "$HOME/Library/LaunchAgents"

    # Generate and install plist
    echo "Creating LaunchAgent..."
    generate_plist > "$PLIST_PATH"

    # Load the agent
    echo "Loading LaunchAgent..."
    if launchctl load -w "$PLIST_PATH"; then
        echo ""
        echo "Verifying LaunchAgent started correctly..."
        sleep 2

        # Check if agent is actually running (not failed)
        local agent_status
        agent_status=$(launchctl list | grep "$PLIST_NAME" | awk '{print $1}')

        if [[ "$agent_status" == "-" ]]; then
            # Agent is running (- means no exit code, i.e., still running)
            echo ""
            echo "Installation complete!"
            echo ""
            echo "The light will now automatically turn on when your camera activates"
            echo "and turn off when it deactivates."
            echo ""
            echo "Logs: $LOG_FILE"
            echo "       /tmp/elgato-light-stdout.log"
            echo "       /tmp/elgato-light-stderr.log"
            echo ""
            echo "To uninstall: $0 uninstall"
        else
            # Agent exited with an error
            echo ""
            echo "WARNING: LaunchAgent started but exited with code $agent_status"
            echo ""
            local stderr_content
            stderr_content=$(cat /tmp/elgato-light-stderr.log 2>/dev/null | tail -5)
            if [[ -n "$stderr_content" ]]; then
                echo "Error log:"
                echo "$stderr_content"
                echo ""
            fi

            if echo "$stderr_content" | grep -q "Operation not permitted"; then
                echo "This is a macOS security restriction. To fix:"
                echo ""
                echo "  1. Move the script outside Desktop/Downloads/Documents:"
                echo "     mkdir -p ~/.local/bin"
                echo "     cp \"$SCRIPT_PATH\" ~/.local/bin/"
                echo "     ~/.local/bin/elgato-light.sh install"
                echo ""
                echo "  2. Or grant Full Disk Access to /bin/bash:"
                echo "     System Settings > Privacy & Security > Full Disk Access"
                echo "     Click + and add /bin/bash (press Cmd+Shift+G to type path)"
            fi
            return 1
        fi
    else
        echo "Failed to load LaunchAgent"
        return 1
    fi
}

# Uninstall the LaunchAgent
uninstall_agent() {
    echo "Uninstalling Elgato Light camera sync..."

    if [[ -f "$PLIST_PATH" ]]; then
        launchctl unload "$PLIST_PATH" 2>/dev/null || true
        rm -f "$PLIST_PATH"
        echo "LaunchAgent removed."
    else
        echo "LaunchAgent not found (already uninstalled?)."
    fi

    # Clean up cache
    rm -f /tmp/elgato-light-host.cache

    echo "Uninstallation complete."
}

# Show usage
usage() {
    cat <<EOF
Elgato Key Light Camera Sync

Usage: $0 <command>

Commands:
    discover    Find Elgato lights on your network
    test        Test connection to the configured light
    on          Turn the light on
    off         Turn the light off
    status      Get current light status
    install     Install LaunchAgent for automatic control
    uninstall   Remove LaunchAgent
    monitor     Run the camera monitor (used internally)

Configuration:
    Edit the CONFIGURATION section at the top of this script to set:
    - LIGHT_HOST: Your light's hostname (or leave empty for auto-discovery)
    - BRIGHTNESS: Light brightness (0-100)
    - TEMPERATURE: Color temperature (143=warm to 344=cool)

Examples:
    $0 discover          # Find lights on your network
    $0 test              # Verify connection works
    $0 install           # Set up automatic camera sync
    $0 on                # Manually turn light on
EOF
}

# Main entry point
main() {
    local command="${1:-}"

    case "$command" in
        discover)
            discover_lights 5
            ;;
        test)
            test_connection
            ;;
        on)
            set_light on
            ;;
        off)
            set_light off
            ;;
        status)
            get_status
            ;;
        install)
            install_agent
            ;;
        uninstall)
            uninstall_agent
            ;;
        monitor)
            monitor_camera
            ;;
        -h|--help|help)
            usage
            ;;
        "")
            usage
            exit 1
            ;;
        *)
            echo "Unknown command: $command"
            echo ""
            usage
            exit 1
            ;;
    esac
}

main "$@"
