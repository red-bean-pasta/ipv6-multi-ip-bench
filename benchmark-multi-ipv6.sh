#! /bin/bash


set -eu -o pipefail


Interactive=true

declare Host User Port Key Socket
declare Interface Prefix
declare Count Duration
declare Test_Existing
declare Keep_Winner

declare -A Addresses
declare -A Test_Set
declare Winner

Result_Record=$(mktemp)
Socket=$(mktemp -u --suffix=".sock")


Main(){
	ParseArgs "$@"
    echo
    CheckLocalIperf
	echo
    InitializeServerInfo
    echo
    trap CleanUp EXIT
    CreateMasterConnection
    echo
    CheckServerIperf
    echo
    GetServerIpv6
    echo
    GetTestCount
    echo
    StartServerIperf
    echo
    CheckServerIperfReachable
    echo
    GenerateRandomIp
    echo
    RunTest
    echo
    Rank
    echo
}


ShowHelp(){ cat <<EOF
Benchmark the download speed of multiple IPv6 addresses with iperf3 between the local machine and a remote server.

Run without arguments to start in interactive mode.

Usage:
  $(basename "$0") [options]

Options:
    --help
        Show this help message and exit

    --host HOST
        Remote server address

    --user USER
        Username for SSH login on the remote server

    --port PORT
        SSH port to connect to

    --key PATH
        Path to the SSH private key
        If omitted, password authentication is used

    --dev INTERFACE
        Network interface to use when binding generated IPv6 addresses
        If omitted, the script tries to detect it automatically
        You may be prompted if multiple suitable interfaces are found

    --address IP
        Example IPv6 address used to determine the /64 prefix
        If omitted, the script tries to detect it automatically
        You may be prompted if multiple IPv6 prefixes are found

    --number INT
        Number of random IPv6 addresses to generate and test
        Default: 10

    --duration INT
        Duration of each iperf3 test, in seconds
        Default: 10

    --no-test-existing
        Skip testing existing IPv6 addresses

    --no-keep-winner
        Do not keep the IPv6 address with the best measured speed
EOF
}


ParseArgs(){
    while [[ $# -gt 0 ]]; do
		Interactive=true
        case "$1" in
            --help)
				ShowHelp
                exit 0 ;;
            --host)
                Host=$2; shift 2 ;;
            --user)
                User=$2; shift 2 ;;
            --port)
                Port=$2; shift 2 ;;
            --key)
                Key=$2; shift 2 ;;
			--dev)
				Interface=$2; shift 2 ;;
			--prefix)
				Prefix=$2; shift 2 ;;
			--number)
				Count=$2; shift 2;;
			--duration)
				Duration=$2; shift 2;;
			--no-test-existing)
				Test_Existing=false; shift;;
            --no-keep-winner)
                Keep_Winner=false; shift;;
            *)
                ShowHelp
                echo
                Log "Unknown option: $1"
                exit 1 ;;
        esac
    done

	if ! $Interactive; then
		: "${Count:=10}"
		: "${Duration:=10}"
		: "${Test_Existing:=true}"
		: "${Keep_Winner:=true}"
	fi
}


InitializeServerInfo(){
	if $Interactive; then
		[[ -v $Host ]] && read -rp "SSH server hostname or IP: " Host
		[[ -v $User ]] && read -rp "SSH username [default root]: " User
		[[ -v $Port ]] && read -rp "SSH port [default 22]: " Port
		[[ -v $Key ]] && read -rp "SSH key absoulte path, return if using keys under ~/.ssh/config or password: " Key
    fi

    Host=$(Trim "$Host")
    User=$(Trim "${User:-root}")
    Port=$(Trim "${Port:-22}")
    Key=$(Trim "${Key:-}")

	local required; for required in {$Host,$User,$Port}; do
		if [[ -z ${required:-} ]]; then
			Log "Server info incomplete. Aborting..."
			exit 1
		fi			
	done
}


CreateMasterConnection(){
    Log "Creating master SSH connection..."
    local commands=("ssh" "-f" "-M" "-N" "-o" "ControlPath=$Socket" "-o" "ControlPersist=yes" "-p" "$Port")
    [[ -n "$Key" ]] && commands+=("-i" "$Key")
    commands+=("$User@$Host")

    "${commands[@]}"
    Log "Master SSH connection created at $Socket"
}


CheckLocalIperf(){
    Log "Checking if iperf3 is installed locally..."
    if command -v iperf3 >/dev/null 2>&1; then
        Log "Local iperf3 found"
    else
        Log "[!] Local iperf3 not found"
        Log "Please install it from a new terminal before proceeding"
        read -rp "Return after installation completed: "
        command -v iperf3 >/dev/null 2>&1 || { Log "[!] iperf still not found locally. Aborting..."; exit 1; }
    fi
}


CheckServerIperf(){
    Log "Checking if iperf3 is installed on remote server..."

    if SshRunCommand "command -v iperf3 >/dev/null 2>&1"; then
        Log "iperf3 found on remote server"
    else
        Log "[!] iperf3 not found on remote server"
        Log "Please install before proceeding"
        Log "You'll enter a SSH session for manual installation. Use command \`exit\` to close the session when installation is completed"
        EnterSsh
        SshRunCommand "command -v iperf3 >/dev/null 2>&1" || { Log "[!] iperf still not found on remote server. Aborting..."; exit 1; }
    fi
}


GetServerIpv6(){
    Log "Detecting local IPv6 default interface and prefix..."
    local tmp interface prefix 
    local count

	if [[ -v Interface ]]; then
		interface=$Interface
	else
		tmp=$(SshRunCommand "ip -o -6 addr show scope global | grep -v \"inet6 f\" | awk '{print \$2}'")
		local -a interfaces; readarray -t interfaces < <(printf "%s\n" "$tmp" | sort -u)
		count=${#interfaces[@]}
		if (( count == 1 )); then
			interface=${interfaces[0]}
			Log "Detected only one interface: $interface"
		elif (( count == 0 )); then
			Log "[!] Could not detect default IPv6 interface via routing table"
			read -rp "Please enter interface name manually (e.g., eth0): " interface
			interface=$(Trim "$interface")
		elif (( count > 1)); then
			Log "Detected multiple interfaces with public IPv6 address"
			interface=$(PickFromArray "${interfaces[@]}")
		fi	
	fi
    
	if [[ -v Prefix ]]; then
		prefix=$Prefix
	else
		tmp=$(SshRunCommand "ip -6 addr show dev '$interface' scope global | grep -v \"inet6 f\" | grep -oP 'inet6 \\K[0-9a-f:]+'")
		local -a addresses; readarray -t addresses < <(printf "%s\n" "$tmp" | sort -u)
		ConvertArrayToAssociated Addresses "${addresses[@]}"
		if (( ${#addresses[@]} == 0 )); then
			Log "[!] No global IPv6 address found on interface $interface"
			local a; read -rp "Please enter an example public IPv6 address manually: " a
			addresses+=("$a")
		fi
		local -A prefixes; local p; local a; for a in "${addresses[@]}"; do # Deduplicates addresses
			p=$(ExpandIpv6 "$a" | awk -F':' '{print $1":$2:"$3":"$4}')
			prefixes["$p"]=$a
		done
		count=${#prefixes[@]}
		if (( count == 1 )); then
			prefix=${!prefixes[*]}
		else
			Log "Detected multiple public IPv6 addresses"
			prefix=$(PickFromArray "${!prefixes[@]}")
		fi
	fi

    Interface=$interface
	Log "Using interface $Interface"
    Prefix=$prefix
    Log "Using prefix $Prefix"
}


GetTestCount(){
	if ! $Interactive; then
		return 0
	fi
    local count first_time=true
	while ! [[ "$count" =~ ^[0-9]+$ ]] || [ "$count" -le 0 ]; do
		if ! $first_time; then
			Log "[!] Invalid number"
			Log "Let's try again"
		fi
		read -rp "How many IPv6 addresses to test? [default 10]: " count
		count=$(Trim "${count:-10}") 
		first_time=false
	done
	Count=$count
}


StartServerIperf(){
    Log "Starting iperf3 server on remote host..."
    
    if SshRunCommand "nohup iperf3 -s > /dev/null 2>&1 &"; then
        sleep 2
        Log -n "iperf3 server should be running as pid: "
        SshRunCommand "pgrep iperf3"
    else
        Log "[!] Failed to start iperf3 remotely. Aborting..."
        exit 1
    fi
}


CheckServerIperfReachable() {
    Log "Checking the reachability to $Host:5201..."

    if CheckPortOpen "$Host" 5201; then
        Log "Port 5201 appears reachable"
    else
        Log "[!] Port 5201 seems to be BLOCKED"
        Log "Probably a firewall issue"
        Log "You'll enter a SSH session to manually allow TCP connection to port 5201 using your server distro's default firewall tool. Use command \`exit\` if completed"
        EnterSsh
        CheckPortOpen "$Host" 5201 || { Log "[!] Port 5201 seems still to be BLOCKED. Aborting..."; exit 1; }
    fi
}


GenerateRandomIp(){
    Log "Generating $Count IPv6 addresses in $Prefix::/64 and adding them to $Interface..."
    local i=0; declare -A generated 
    
    local ip; while [[ $i -lt $Count ]]; do
        ip="$Prefix:$(GenereateRandomIpAffix)"

        if ! [[ ${generated[$ip]+_} || ${Addresses[$ip]+_} ]]; then
            generated["$ip"]=1
            (( i++ ))
        fi
    done

    Log "Adding generated IPv6 addresses to the interface $Interface... This will prompt password for sudo priviledge"
    AddTestIp "${!generated[@]}"

    ConvertArrayToAssociated Test_Set "${!generated[@]}"
}


RunTest(){
    Log "Running iperf3 download tests for each IPv6 addresses..."
    local test_set ip result line value unit rate

	if $Interactive; then
    	local duration first_time=true
		while [[ ! $duration =~ ^[1-9][0-9]*$ ]]; do
			! $first_time && Log "Invalid input. Let's try again"
			read -rp "How much duration should each test take, in seconds? [Default 10]: " duration
			duration=$(Trim "${duration:-10}")
			first_time=false
		done
		Duration=$duration
	fi

	if $Interactive && [[ ${#Addresses[@]} -gt 0 ]]; then
		local answer; read -rp "Test original IPv6 addresses as well? Takes more time but good for benchmarking. Type anything for yes, return for no: " answer
		[[ -n $answer ]] && CopyArrayToArray test_set "${!Addresses[@]}"
		echo
	fi

    CopyArrayToArray test_set "${!Test_Set[@]}"
    for ip in "${test_set[@]}"; do
        Log "Testing for $ip"

        if CheckPortOpen "$Host" 5201; then
            Log "$ip reacheable"
        else 
            Log "[!] $ip not reachable. Skipping..."
            echo
            continue
        fi

        if ! result=$(IperfIp "$ip" "$Duration"); then
            Log "[!] iperf3 failed for $ip"
            continue
        fi
        line=$(echo "$result" | awk '/sender/ {print $(NF-3), $(NF-2)}')
        Log "Result for $ip: $line"
        echo

        read -r value unit <<< "$(echo "$line" | xargs)"
        rate=$(awk -v value="$value" -v unit="$unit" '
            BEGIN {
                f = 1;
                if (unit ~ /^K/) f = 1e3;
                else if (unit ~ /^M/) f = 1e6;
                else if (unit ~ /^G/) f = 1e9;
                printf "%.0f", value * f;
            }')
        echo "$ip $rate" >> "$Result_Record"
    done
}


Rank(){
    Log "Ranking test results..."
    [[ ! -s "$Result_Record" ]] && { Log "[!] No successful iperf3 results"; exit 1; }
    
    local sorted_result="/tmp/${Host}_iperf3_ipv6_results_$$.txt"
    sort -k2 -n -r "$Result_Record" | tee "$sorted_result"
    Log "Sorted results saved to: $sorted_result"
    echo

    local line ip rate
    line=$(sort -k2 -n -r "$Result_Record" | head -n 1)
    ip=$(echo "$line" | awk '{print $1}')
    rate=$(echo "$line" | awk '{print $2/1e6}')
    Log "Winner: $ip"
    Log "Rate: $rate Mbps"
    Log "From $( [[ ${Addresses[$ip]+_} ]] && echo "original" || echo "test" ) addresses"

    Winner=$ip
}


CleanUp() {
    Log "Cleaning up..."
   
    if [[ -n "$Winner" && -z "${Addresses["$Winner"]+_}" ]]; then
        if $Interactive; then
        	local answer; read -rp "Keep the winner address? Type anything for yes, return for no: " answer
            [[ -n $answer ]] && Keep_Winner=true || Keep_Winner=false
        fi
        $Keep_Winner && unset "Test_Set[$Winner]"
    fi

    if (( ${#Test_Set[@]} != 0 )); then
        DeleteTestIp "${!Test_Set[@]}"
        Log "Deleted all test IPv6 addresses"
    fi

    SshRunCommand "pkill iperf3"
    Log "Stopped iperf3 process"

    ssh -S "$Socket" -O exit -p "$Port" "$User@$Host" 2>/dev/null || true
    rm -f "$Socket"
    Log "Master SSH connection socket removed"

    rm "$Result_Record"
    Log "Removed temporary test result record file"
}


AddTestIp(){
    SshTtyRunCommand "$(GenerateAddOrDeleteIpCommand "add" "$@")"
}


DeleteTestIp(){
    SshTtyRunCommand "$(GenerateAddOrDeleteIpCommand "del" "$@")"
}


IperfIp(){
    local i ip=$1 duration=$2
    for((i=0; i<3; i++)); do
        if timeout $(( duration + 3 )) stdbuf -oL iperf3 -6 -R -c "$ip" -t "$duration" 2>&1 | tee /dev/tty; then # timeout as fail-safe # redirect to tty for better interactivity
            return 0
        else
            Log "Attempt $i: Failed to run iperf3 for $ip"
        fi
    done
    return 1
}


GenerateAddOrDeleteIpCommand(){
    local command=$1 result; shift
    if [[ $command != "add" && $command != "del" ]]; then
        Log "[BUG] No command provided. Use [ add | del ]"
        exit 1
    fi
    
    for ip in "$@"; do
        result+="ip addr $command $ip/64 dev $Interface 2>/dev/null; "
    done
    echo "sudo sh -c \"$result\""
}


GenereateRandomIpAffix(){
    printf '%x:%x:%x:%x' $((RANDOM%65536)) $((RANDOM%65536)) $((RANDOM%65536)) $((RANDOM%65536))
}


SshRunCommand(){
    local command="$1"
    ssh -S "$Socket" -p "$Port" "$User@$Host" "$command"
}


SshTtyRunCommand(){
    local command="$1"
    ssh -tt -S "$Socket" -p "$Port" "$User@$Host" "$command"
}


EnterSsh(){
    Log "Entering SSH connection for manual intervention..."
    ssh -S "$Socket" -p "$Port" "$User@$Host"
}


CheckPortOpen(){
    local i host=$1 port=$2
    for ((i=0; i<3; i++)); do
        if curl -v -6 -m 1 "telnet://[$host]:$port" 2>&1 | grep -iq "established"; then
            return 0
        else
            Log "Attempt $i: Failed to check if port $port of $host is open"
        fi
    done
    return 1    
}


ExpandIpv6() {
    local ip; ip=$(Trim "$1")
    local -a left_parts right_parts
    if [[ $ip == *::* ]]; then
        IFS=: read -r -a left_parts <<< "${ip%%::*}"
        IFS=: read -r -a right_parts <<< "${ip##*::}"
    else
        IFS=: read -r -a left_parts <<< "$ip"
        right_parts=()
    fi

    local missing; missing=$((8 - ${#left_parts[@]} - ${#right_parts[@]}))

    local full_parts=("${left_parts[@]}")
    local i; for ((i=0; i<missing; i++)); do
        full_parts+=("0000")
    done
    full_parts+=("${right_parts[@]}")

    if (( ${#full_parts[@]} == 8 )); then
        IFS=":"; echo "${full_parts[*]}"
        return 0
    else
        Log "Invalid IPv6 address: $ip"
        return 1
    fi
}


PickFromArray(){
    local -a array=("$@")
    local count; count=${#array[@]}

    for((i=0; i<count; i++)); do
        Log "$i. ${array[i]}"
    done

    local answer; read -rp "Choose by index: " answer
    answer=$(Trim "$answer")

    if ! [[ "$answer" =~ ^[0-9]+$ ]] || ! (( answer >= 0 && answer < count )); then
        Log "Invalid input. Aborting..."
        exit 1
    fi
    
    echo "${array[$answer]}"
}


ConvertArrayToAssociated(){
    declare -n _ref=$1; shift
    local item
    for item in "$@"; do
        _ref["$item"]=true
    done
}


CopyArrayToArray(){
    declare -n _ref=$1; shift
    local item
    for item in "$@"; do
        _ref+=("$item")
    done
}


Trim(){
    echo "$1" | sed -E 's/^\s+//;s/\s+$//'
}


Log(){
    printf "%s\n" "$@" >&2
}


Main "$@"