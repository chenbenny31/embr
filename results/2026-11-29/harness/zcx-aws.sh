#!/bin/bash
# Two AWS hosts in one placement group for bench/zc_inpath.sh: launch, deploy, run, fetch, tear down.
# Everything it creates is recorded in ./state and removed by "down"; nothing else in the account is touched.
#   AWS_PROFILE=<profile> REPO=<embr working tree> zcx-aws.sh check | up | deploy | key | run | status | wait |
#                                                             fetch <dir> | down | sweep | all <dir>
# The hosts end themselves LIFETIME_MIN after launch whatever happens here (shutdown behaviour: terminate).
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
STATE=$here/state
KEYFILE=$here/desktop-key
PROFILE=${AWS_PROFILE:?}
REGION=${REGION:-us-east-1}
TYPE=${TYPE:-c5n.2xlarge}
LIFETIME_MIN=${LIFETIME_MIN:-180}
BUDGET_MIN=${BUDGET_MIN:-80}          # no round of the matrix is started that would end after this
SEED=${SEED:-20261129}

a()      { aws --profile "$PROFILE" --region "$REGION" --output text "$@"; }
put()    { echo "$1=$2" >> "$STATE"; }
get()    { sed -n "s/^$1=//p" "$STATE" 2>/dev/null | tail -1; }
need()   { local v; v=$(get "$1"); [[ -n "$v" ]] || { echo "no $1 in the state file" >&2; exit 1; }; echo "$v"; }
SSH_OPTS=(-i "$KEYFILE" -o IdentitiesOnly=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile="$here/known_hosts"
          -o LogLevel=ERROR -o ConnectTimeout=10 -o BatchMode=yes -o ServerAliveInterval=15)
on()     { local role=$1; shift; ssh "${SSH_OPTS[@]}" "ec2-user@$(need "${role}_ip")" "$@"; }

ami() { # -> "kernel name image-id root-device" of the Amazon Linux 2023 image with the newest kernel
    a ec2 describe-images --owners amazon \
        --filters 'Name=name,Values=al2023-ami-2023.*-kernel-*-x86_64' 'Name=state,Values=available' \
        --query 'Images[].[Name,ImageId,RootDeviceName]' |
        awk '{ k = $1; sub(/.*-kernel-/, "", k); sub(/-x86_64$/, "", k); print k, $1, $2, $3 }' |
        sort -k1,1V -k2,2V | tail -1
}
zone() { # first availability zone that offers the instance type
    a ec2 describe-instance-type-offerings --location-type availability-zone \
        --filters "Name=instance-type,Values=$TYPE" --query 'InstanceTypeOfferings[].Location' | tr '\t' '\n' | sort | head -1
}

cmd_check() { # read-only: nothing is created
    a sts get-caller-identity --query Account > /dev/null && echo "credentials: accepted"
    echo "vCPU quota, on-demand standard instances: $(a service-quotas get-service-quota --service-code ec2 --quota-code L-1216C47A --query Quota.Value 2>&1 | tail -1) (two $TYPE need $(( 2 * $(a ec2 describe-instance-types --instance-types "$TYPE" --query 'InstanceTypes[0].VCpuInfo.DefaultVCpus') )))"
    echo "price, $TYPE Linux on demand in $REGION, USD per hour: $(aws --profile "$PROFILE" --region us-east-1 --output text pricing get-products --service-code AmazonEC2 \
        --filters Type=TERM_MATCH,Field=instanceType,Value="$TYPE" Type=TERM_MATCH,Field=regionCode,Value="$REGION" \
                  Type=TERM_MATCH,Field=operatingSystem,Value=Linux Type=TERM_MATCH,Field=tenancy,Value=Shared \
                  Type=TERM_MATCH,Field=preInstalledSw,Value=NA Type=TERM_MATCH,Field=capacitystatus,Value=Used \
        --query 'PriceList[0]' 2>&1 | grep -o '"USD": *"[0-9.]*"' | head -1 || echo "not available with this credential")"
    local kernel image_name image_id root_dev out
    read -r kernel image_name image_id root_dev <<< "$(ami)"
    echo "image: ${image_name:-NONE} (kernel ${kernel:-?}), zone $(zone || echo NONE), network: $(a ec2 describe-instance-types --instance-types "$TYPE" --query 'InstanceTypes[0].NetworkInfo.NetworkPerformance')"
    out=$(a ec2 run-instances --dry-run --image-id "$image_id" --instance-type "$TYPE" --count 2 2>&1 || true)
    echo "launch check: $(sed -n 's/.*(\([A-Za-z.]*\)).*/\1/p' <<< "$out" | head -1) (DryRunOperation means allowed)"
}

cmd_up() {
    [[ -e "$STATE" ]] && { echo "a state file exists: run down first" >&2; exit 1; }
    local name my_ip role kernel image_name image_id root_dev group id az
    name="embr-zcx-$(date -u +%Y%m%d-%H%M)"
    my_ip=$(curl -s --max-time 10 https://checkip.amazonaws.com)
    [[ "$my_ip" =~ ^[0-9.]+$ ]] || { echo "cannot find this machine's public address" >&2; exit 1; }
    put name "$name"; put launched "$(date -u +%Y-%m-%dT%H:%MZ)"
    ssh-keygen -q -t ed25519 -N '' -C "$name" -f "$KEYFILE"
    printf '#!/bin/bash\nshutdown -h +%s --no-wall\n' "$LIFETIME_MIN" > "$here/userdata.sh"
    read -r kernel image_name image_id root_dev <<< "$(ami)"; az=$(zone)
    a ec2 import-key-pair --key-name "$name" --public-key-material "fileb://$KEYFILE.pub" --query KeyName > /dev/null; put key "$name"
    a ec2 create-placement-group --group-name "$name" --strategy cluster > /dev/null; put placement "$name"
    group=$(a ec2 create-security-group --group-name "$name" --description "embr send-path benchmark, temporary" --query GroupId); put group "$group"
    a ec2 authorize-security-group-ingress --group-id "$group" --protocol tcp --port 22 --cidr "$my_ip/32" > /dev/null
    a ec2 authorize-security-group-ingress --group-id "$group" --protocol -1 --source-group "$group" > /dev/null # the two hosts to each other
    for role in send recv; do
        id=$(a ec2 run-instances --image-id "$image_id" --instance-type "$TYPE" --key-name "$name" --security-group-ids "$group" \
            --placement "AvailabilityZone=$az,GroupName=$name" \
            --instance-initiated-shutdown-behavior terminate --user-data "file://$here/userdata.sh" \
            --block-device-mappings "DeviceName=$root_dev,Ebs={VolumeSize=20,VolumeType=gp3,DeleteOnTermination=true}" \
            --tag-specifications "ResourceType=instance,Tags=[{Key=Name,Value=$name-$role}]" --query 'Instances[0].InstanceId')
        put "${role}_id" "$id"
        echo "$role: launched in $az from $image_name"
    done
    for role in send recv; do
        a ec2 wait instance-running --instance-ids "$(need "${role}_id")"
        read -r pub priv <<< "$(a ec2 describe-instances --instance-ids "$(need "${role}_id")" \
            --query 'Reservations[0].Instances[0].[PublicIpAddress,PrivateIpAddress]')"
        put "${role}_ip" "$pub"; put "${role}_private" "$priv"
    done
    for role in send recv; do
        for _ in $(seq 60); do on "$role" true 2>/dev/null && break; sleep 5; done
        echo "$role: up, kernel $(on "$role" uname -r), $(on "$role" nproc) CPUs"
    done
}

cmd_deploy() { # the working tree as it is, as one archive with a checksum; both hosts build that
    local repo=${REPO:?REPO: the embr working tree} sum id role send_rc="" recv_rc=""
    ( cd "$repo" && git ls-files -c -o --exclude-standard -z -- . ':!docs' ':!data' ':!results' ':!*.html' ':!*.pdf' ':!*.png' |
        tar --null -T - -czf "$here/embr-src.tar.gz" )
    sum=$(sha256sum "$here/embr-src.tar.gz" | cut -d' ' -f1)
    id="$(git -C "$repo" rev-parse --short HEAD)+${sum:0:12}"
    { echo "build_id: $id"; echo "archive sha256: $sum"; echo "files: $(tar -tzf "$here/embr-src.tar.gz" | wc -l)"
      echo "changed against the commit:"; git -C "$repo" status --porcelain -- . ':!docs' ':!data' ':!results' ':!*.html' ':!*.pdf' ':!*.png' | sed 's/^/  /'; } > "$here/deploy.txt"
    cat "$here/deploy.txt"
    for role in send recv; do
        scp -q "${SSH_OPTS[@]}" "$here/embr-src.tar.gz" "ec2-user@$(need "${role}_ip"):"
        on "$role" "echo '$sum  embr-src.tar.gz' | sha256sum -c --quiet && rm -rf embr && mkdir embr && tar -xzf embr-src.tar.gz -C embr && echo '$id' > embr/BUILD_ID &&
            sudo dnf install -y -q git tar iproute-tc > /dev/null 2>&1; rm -f install.rc; cd embr &&
            ( nohup setsid bash -c 'BUILD_EMBR=1 bash install.sh > ~/install.log 2>&1; echo \$? > ~/install.rc' > /dev/null 2>&1 < /dev/null & )"
    done
    for _ in $(seq 180); do
        send_rc=$(on send 'cat install.rc 2>/dev/null' || true); recv_rc=$(on recv 'cat install.rc 2>/dev/null' || true)
        [[ -n "$send_rc" && -n "$recv_rc" ]] && break
        sleep 10
    done
    for role in send recv; do
        echo "$role: install exit status $(on "$role" 'cat install.rc 2>/dev/null || echo none'), build $(on "$role" 'cat embr/BUILD_ID'), $(on "$role" 'ls embr/build/embr 2>/dev/null || echo "no embr binary"')"
    done
    [[ "$send_rc" == 0 && "$recv_rc" == 0 ]] || { on send 'tail -25 install.log'; on recv 'tail -25 install.log'; exit 1; }
}

cmd_key() { # the receiver gets its own key for the sender, over the private address
    on recv 'test -f ~/.ssh/bench || ssh-keygen -q -t ed25519 -N "" -f ~/.ssh/bench; cat ~/.ssh/bench.pub' | on send 'cat >> ~/.ssh/authorized_keys'
    on recv "ssh -i \$HOME/.ssh/bench -o StrictHostKeyChecking=no -o BatchMode=yes -o ConnectTimeout=10 ec2-user@$(need send_private) true" &&
        echo "the receiver reaches the sender over ssh"
}

cmd_run() { # probes, then the matrix, detached on the receiver
    on recv "rm -f zcx.rc; cd embr && ( nohup setsid bash -c 'SENDER=ec2-user@$(need send_private) SSH_KEY=\$HOME/.ssh/bench OUT=\$HOME/zcx-results \
        SEED=$SEED BUDGET_MIN=$BUDGET_MIN ${RUN_ENV:-} bash bench/zc_inpath.sh > ~/zcx.log 2>&1; echo \$? > ~/zcx.rc' > /dev/null 2>&1 < /dev/null & )"
    echo "started on the receiver"
}

cmd_status() {
    on recv 'echo "exit: $(cat zcx.rc 2>/dev/null || echo running)"; cat zcx-results/status.txt 2>/dev/null | tail -4; tail -3 zcx.log;
             echo "matrix rows: $(( $(wc -l < zcx-results/runs.csv 2>/dev/null || echo 1) - 1 )), pre-flight rows: $(( $(wc -l < zcx-results/preflight.csv 2>/dev/null || echo 1) - 1 ))"'
}

cmd_wait() { # until the runner has exited; 0 only if it ended with 0
    local rc=""
    for _ in $(seq 240); do
        rc=$(on recv 'cat zcx.rc 2>/dev/null' || true)
        [[ -n "$rc" ]] && break
        sleep 30
    done
    cmd_status
    [[ "$rc" == 0 ]]
}

cmd_fetch() { # <dir>: the results as written on the receiver
    local dest=$1
    mkdir -p "$dest/harness"
    scp -q -r "${SSH_OPTS[@]}" "ec2-user@$(need recv_ip):zcx-results/." "$dest/"
    scp -q "${SSH_OPTS[@]}" "ec2-user@$(need recv_ip):zcx.log" "$dest/runner.log"
    cp "$here/deploy.txt" "$dest/harness/"; sed -e 's/^\(PROFILE=\).*/\1${AWS_PROFILE:?}/' "$0" > "$dest/harness/zcx-aws.sh"
    echo "$dest: $(find "$dest" -type f | wc -l) files, $(( $(wc -l < "$dest/runs.csv") - 1 )) rows"
}

cmd_down() {
    local role id left
    for role in send recv; do
        id=$(get "${role}_id")
        [[ -n "$id" ]] && { a ec2 terminate-instances --instance-ids "$id" --query 'TerminatingInstances[0].CurrentState.Name' || echo "FAILED: terminate $role"; }
    done
    for role in send recv; do
        id=$(get "${role}_id")
        [[ -n "$id" ]] && { a ec2 wait instance-terminated --instance-ids "$id" || echo "FAILED: wait for $role"; }
    done
    [[ -n "$(get group)" ]] && { a ec2 delete-security-group --group-id "$(get group)" > /dev/null || echo "FAILED: security group"; }
    [[ -n "$(get key)" ]] && { a ec2 delete-key-pair --key-name "$(get key)" > /dev/null || echo "FAILED: key pair"; }
    [[ -n "$(get placement)" ]] && { a ec2 delete-placement-group --group-name "$(get placement)" > /dev/null || echo "FAILED: placement group"; }
    left=$(a ec2 describe-instances --filters "Name=tag:Name,Values=$(get name)-*" \
        "Name=instance-state-name,Values=pending,running,stopping,stopped" --query 'length(Reservations[].Instances[])' || echo unknown)
    echo "instances of this run still alive: $left; security groups: $(a ec2 describe-security-groups --filters "Name=group-name,Values=$(get name)" --query 'length(SecurityGroups)' || echo unknown); placement groups: $(a ec2 describe-placement-groups --filters "Name=group-name,Values=$(get name)" --query 'length(PlacementGroups)' || echo unknown)"
    rm -f "$KEYFILE" "$KEYFILE.pub" "$here/known_hosts" "$here/userdata.sh"
    mv "$STATE" "$STATE.done-$(date -u +%H%M%S)"
}

cmd_sweep() { # read-only: instances not terminated, in every region this account has enabled
    local r n
    for r in $(aws --profile "$PROFILE" --region "$REGION" --output text ec2 describe-regions --query 'Regions[].RegionName'); do
        n=$(aws --profile "$PROFILE" --region "$r" --output text ec2 describe-instances \
            --filters "Name=instance-state-name,Values=pending,running,stopping,stopped" --query 'length(Reservations[].Instances[])' 2>/dev/null || echo "?")
        [[ "$n" == 0 ]] || echo "$r: $n instances not terminated"
    done
    echo "sweep done"
}

cmd_all() { # <dir>: the whole run; the hosts are removed however it ends
    local dest=$1
    cmd_check
    trap 'cmd_down' EXIT
    cmd_up; cmd_deploy; cmd_key; cmd_run
    cmd_wait || echo "the runner did not end with 0: fetching what there is"
    cmd_fetch "$dest"
}

cmd=${1:-}; shift || true
case "$cmd" in
    check|up|deploy|key|run|status|wait|fetch|down|sweep|all) "cmd_$cmd" "$@" ;;
    *) sed -n '2,5p' "$0"; exit 2 ;;
esac
