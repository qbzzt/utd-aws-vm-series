# cloud-init runs this script without a locale. The instance's AWS CLI (Python
# 2.7) then fails to print output that contains non-ASCII characters, such as
# the PAN-OS console log.
export LANG=en_US.UTF-8 LC_ALL=en_US.UTF-8 PYTHONIOENCODING=utf-8

function install_prerequisites() {
    sudo yum install -y jq
    sudo yum install -y wget
}

# Function to check if Terraform is installed already, if not, then download and installed the version of Terraform as required.
function install_terraform() {
    # Sticking to Terraform v1.1.7 as it was used for the development of this code-base
    TERRAFORM_VERSION="1.1.7"

    # Check if terraform is already installed and display the version of terraform as installed
    [[ -f ${HOME}/bin/terraform ]] && echo "`${HOME}/bin/terraform version` already installed at ${HOME}/bin/terraform" && return 0

    TERRAFORM_DOWNLOAD_URL=$(curl -sL https://releases.hashicorp.com/terraform/index.json | jq -r '.versions[].builds[].url' | egrep 'linux.*amd64' | egrep "${TERRAFORM_VERSION}" | egrep -v 'rc|beta|alpha')
    TERRAFORM_DOWNLOAD_FILE=$(basename $TERRAFORM_DOWNLOAD_URL)

    echo "Downloading Terraform v$TERRAFORM_VERSION from '$TERRAFORM_DOWNLOAD_URL'"

    # Download and install Terraform v1.1.7 as that is the version used for the development of this code-base.
    # TODO: Once Base and Ceiling versions have been validated, the code here will be modified to download the Ceiling version of terraform as required by the scripts in this code-base.
    mkdir -p ${HOME}/bin/ && cd ${HOME}/bin/ && wget $TERRAFORM_DOWNLOAD_URL && unzip $TERRAFORM_DOWNLOAD_FILE && rm $TERRAFORM_DOWNLOAD_FILE

    # Display an confirmation of the successful installation of Terraform.
    echo "Installed: `${HOME}/bin/terraform version`"
}

# Plaintext of the admin <phash> in bootstrap.xml (the lab's documented login)
LAB_ADMIN_PASSWORD="Paloalto@1"

# Marketplace listings to try, in order of preference. A new CloudShare account
# is usually subscribed to only one of them, and launching from a listing the
# account isn't subscribed to fails with OptInRequired.
FW_PRODUCT_CODES="e9yfvyj3uag5uo5j2hjikv74n hd44w1chf26uv4p52cdynb2o 6njl1pau431dv1qxipg63mvah"

# SSH key pair used only by setup.sh to reach the firewall before its config is
# loaded. The private key never leaves this instance.
FW_KEY_NAME="vmseries-setup-key"
FW_KEY_FILE="/home/ec2-user/aws-vm-series/terraform/vmseries/vmseries-setup-key"

# Set AWS_DEFAULT_REGION and THIS_SUBNET from instance metadata
function init_aws_env() {
    local token
    token=$(curl -sX PUT http://169.254.169.254/latest/api/token -H "X-aws-ec2-metadata-token-ttl-seconds: 300")
    md() { curl -s -H "X-aws-ec2-metadata-token: $token" "http://169.254.169.254/latest/meta-data/$1"; }
    export AWS_DEFAULT_REGION=$(md placement/region)
    export THIS_SUBNET=$(md "network/interfaces/macs/$(md mac)/subnet-id")
}

# Print the first VM-Series product code this account can launch for the
# fw_version in security-vpc.auto.tfvars. Uses EC2 dry-run launches, which
# create nothing. Must run from terraform/vmseries.
function pick_product_code() {
    local fw_version pc ami
    fw_version=$(grep -oP '^fw_version\s*=\s*"\K[^"]+' security-vpc.auto.tfvars)

    for pc in $FW_PRODUCT_CODES; do
        ami=$(aws ec2 describe-images --owners aws-marketplace \
              --filters "Name=product-code,Values=$pc" "Name=name,Values=PA-VM-AWS-${fw_version}*" \
              --query 'sort_by(Images,&CreationDate)[-1].ImageId' --output text)
        { [ -z "$ami" ] || [ "$ami" = "None" ]; } && continue
        if aws ec2 run-instances --dry-run --image-id "$ami" --instance-type m5.xlarge \
               --subnet-id "$THIS_SUBNET" 2>&1 | grep -q DryRunOperation; then
            echo "$pc"
            return 0
        fi
        echo "Product code $pc ($ami): account not subscribed, trying next" >&2
    done
    echo "No subscribed VM-Series listing has PAN-OS ${fw_version} in ${AWS_DEFAULT_REGION}" >&2
    return 1
}

# Create the firewall's setup key locally and register it in AWS
function create_fw_key() {
    [ -f "$FW_KEY_FILE" ] || ssh-keygen -q -t rsa -b 4096 -N "" -f "$FW_KEY_FILE"
    if ! aws ec2 describe-key-pairs --key-names "$FW_KEY_NAME" >/dev/null 2>&1; then
        aws ec2 import-key-pair --key-name "$FW_KEY_NAME" \
            --public-key-material "fileb://${FW_KEY_FILE}.pub" >/dev/null
    fi
}

# PAN-OS 12.1 ignores mgmt-interface-swap on the firewall's first boot, so the
# management interface comes up on the data ENI and can't be reached. Wait for
# the first boot to finish, then stop and start the firewall once; on the
# second boot the swap is applied.
function restart_firewall_once() {
    local fw_id=$1

    # The first boot is done once PAN-OS management requests a DHCP lease. That
    # check depends on reading the console log, which can fail with this
    # instance's AWS CLI, so also stop waiting once the firewall has been up
    # for 30 minutes (the first boot takes about 20).
    local launch now
    launch=$(date -d "$(aws ec2 describe-instances --instance-ids "$fw_id" \
             --query 'Reservations[].Instances[].LaunchTime' --output text)" +%s)
    echo "Waiting for firewall ${fw_id} to finish its first boot (up to 30 minutes after launch)"
    while true; do
        aws ec2 get-console-output --instance-id "$fw_id" --latest \
            --output text --query Output 2>/dev/null | grep -q 'DHCP: new ip' && break
        now=$(date +%s)
        [ $((now - launch)) -ge 1800 ] && break
        sleep 30
    done

    echo "Restarting firewall ${fw_id} so the management interface swap takes effect"
    aws ec2 stop-instances --instance-ids "$fw_id" >/dev/null
    aws ec2 wait instance-stopped --instance-ids "$fw_id"
    aws ec2 start-instances --instance-ids "$fw_id" >/dev/null
    aws ec2 wait instance-running --instance-ids "$fw_id"
    echo "Firewall ${fw_id} restarted"
}

# Call the PAN-OS XML API. Usage: pan_api <type> [<cmd xml>]
function pan_api() {
    curl -sk -m 120 -H "X-PAN-KEY: $PAN_KEY" "https://${FW_IP}/api/?type=$1" --data-urlencode "cmd=$2"
}

# Bootstrapping from S3 fails on the first boot because management is on the
# data subnet then, and PAN-OS doesn't retry it. Load bootstrap.xml directly:
# set the lab admin password over SSH, then import, load and commit the config
# over the XML API.
function load_lab_config() {
    local bootstrap_xml="../modules/bootstrap_files/bootstrap.xml"
    local phash out job result i pw_set=no
    local ssh_opts="-i $FW_KEY_FILE -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=10"
    phash=$(grep -oP '(?<=<phash>)[^<]+' "$bootstrap_xml" | head -1)

    echo "Setting the admin password on the firewall at ${FW_IP} (retries until PAN-OS is ready)"
    for i in $(seq 1 40); do
        out=$(printf '\n\nset cli pager off\nconfigure\nset mgt-config users admin phash "%s"\ncommit\nexit\nexit\n' "$phash" \
              | timeout 300 ssh -tt $ssh_opts "admin@${FW_IP}" 2>&1)
        echo "$out" | grep -q "Configuration committed successfully" && { pw_set=yes; break; }
        sleep 30
    done
    [ "$pw_set" = yes ] || { echo "Could not set the admin password over SSH"; return 1; }

    PAN_KEY=$(curl -sk -m 60 "https://${FW_IP}/api/?type=keygen" --data-urlencode user=admin \
              --data-urlencode "password=${LAB_ADMIN_PASSWORD}" | grep -oP '(?<=<key>)[^<]+')
    [ -z "$PAN_KEY" ] && { echo "Could not get an API key"; return 1; }

    echo "Importing and loading bootstrap.xml"
    curl -sk -m 120 -H "X-PAN-KEY: $PAN_KEY" -F "file=@${bootstrap_xml}" \
        "https://${FW_IP}/api/?type=import&category=configuration" | grep -q 'status="success"' \
        || { echo "Importing bootstrap.xml failed"; return 1; }
    pan_api op "<load><config><from>bootstrap.xml</from></config></load>" | grep -q 'status="success"' \
        || { echo "Loading bootstrap.xml failed"; return 1; }

    echo "Committing the lab configuration"
    job=$(pan_api commit "<commit></commit>" | grep -oP '(?<=<job>)[0-9]+')
    [ -z "$job" ] && { echo "Commit did not start"; return 1; }
    for i in $(seq 1 60); do
        out=$(pan_api op "<show><jobs><id>${job}</id></jobs></show>")
        echo "$out" | grep -q '<status>FIN</status>' && break
        sleep 10
    done
    result=$(echo "$out" | grep -oP '(?<=<result>)[A-Z]+' | head -1)
    [ "$result" = "OK" ] || { echo "Commit failed:"; echo "$out"; return 1; }
    echo "Lab configuration loaded"
}

function deploy_vmseries_lab() {
    local fw_id
    # Assuming that this setup script is being run from the cloned github repo, changing the current working directory to one from where Terraform will deploy the lab resources.
    SCRIPT_DIR=$(dirname -- "$(readlink -f -- "$0")")
    # pushd "${SCRIPT_DIR}/terraform/vmseries"
    pushd /home/ec2-user/aws-vm-series/terraform/vmseries

    # Initialize terraform
    echo "Initializing directory for lab resource deployment"
    terraform init

    init_aws_env
    create_fw_key

    # Pick a Marketplace listing this account is subscribed to
    PRODUCT_CODE=$(pick_product_code) || { echo "AWS Zero Trust Reference Architecture with VM-Series Lab Deployment Failed!"; exit 1; }
    echo "Using VM-Series Marketplace product code ${PRODUCT_CODE}"

    # Deploy resources
    echo "Deploying Resources required for Palo Alto Networks Reference Architecture for Zero Trust with VM-Series on AWS"
    if ! terraform apply -auto-approve -var="fw_product_code=[\"${PRODUCT_CODE}\"]" -var="fw-ssh-key-name=${FW_KEY_NAME}"; then
        echo "AWS Zero Trust Reference Architecture with VM-Series Lab Deployment Failed!"
        exit 1
    fi

    fw_id=$(aws ec2 describe-instances \
            --filters "Name=tag:Name,Values=*vmseries01" Name=instance-state-name,Values=running \
            --query 'Reservations[].Instances[].InstanceId' --output text)
    [ -z "$fw_id" ] && { echo "Firewall instance not found"; exit 1; }
    FW_IP=$(aws ec2 describe-instances --instance-ids "$fw_id" \
            --query 'Reservations[].Instances[].NetworkInterfaces[?Attachment.DeviceIndex==`1`].Association.PublicIp' --output text)

    restart_firewall_once "$fw_id"
    if ! load_lab_config; then
        echo "AWS Zero Trust Reference Architecture with VM-Series Lab Deployment Failed!"
        exit 1
    fi

    echo "AWS Zero Trust Reference Architecture with VM-Series Lab Deployment Completed successfully!"
    echo "Firewall: https://${FW_IP} (admin / ${LAB_ADMIN_PASSWORD})"
    popd
}

install_prerequisites
install_terraform
deploy_vmseries_lab
