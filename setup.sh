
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

# Call the PAN-OS XML API. Usage: pan_api <type> <cmd xml>
function pan_api() {
    curl -sk -m 120 -H "X-PAN-KEY: $PAN_KEY" "https://${FW_IP}/api/?type=$1" --data-urlencode "cmd=$2"
}

# Wait until the firewall accepts the lab admin login, which means it has
# booted and loaded bootstrap.xml from S3
function wait_for_firewall() {
    local i
    echo "Waiting for the firewall at ${FW_IP} to boot and load its bootstrap config (up to 40 minutes)"
    for i in $(seq 1 80); do
        PAN_KEY=$(curl -sk -m 20 "https://${FW_IP}/api/?type=keygen" --data-urlencode user=admin \
                  --data-urlencode "password=${LAB_ADMIN_PASSWORD}" 2>/dev/null | grep -oP '(?<=<key>)[^<]+')
        [ -n "$PAN_KEY" ] && { echo "Firewall is up with the lab configuration"; return 0; }
        sleep 30
    done
    echo "The firewall didn't accept the lab admin login; bootstrap may have failed"
    return 1
}

# A pay-as-you-go firewall registers itself at boot. If that failed, fetch the
# license now so content updates work.
function license_firewall() {
    local serial i
    serial=$(pan_api op "<show><system><info></info></system></show>" | grep -oP '(?<=<serial>)[^<]+')
    if [ -n "$serial" ] && [ "$serial" != "unknown" ]; then
        echo "Firewall licensed (serial ${serial})"
        return 0
    fi

    echo "Fetching the firewall's license"
    pan_api op "<request><license><fetch></fetch></license></request>" >/dev/null
    for i in $(seq 1 40); do
        sleep 15
        serial=$(pan_api op "<show><system><info></info></system></show>" | grep -oP '(?<=<serial>)[^<]+')
        if [ -n "$serial" ] && [ "$serial" != "unknown" ]; then
            echo "Firewall licensed (serial ${serial})"
            return 0
        fi
    done
    echo "Firewall still has no serial number; run 'request license fetch' on it"
    return 1
}

function deploy_vmseries_lab() {
    # Assuming that this setup script is being run from the cloned github repo, changing the current working directory to one from where Terraform will deploy the lab resources.
    SCRIPT_DIR=$(dirname -- "$(readlink -f -- "$0")")
    # pushd "${SCRIPT_DIR}/terraform/vmseries"
    pushd /home/ec2-user/aws-vm-series/terraform/vmseries

    # Initialize terraform
    echo "Initializing directory for lab resource deployment"
    terraform init

    init_aws_env

    # Pick a Marketplace listing this account is subscribed to
    PRODUCT_CODE=$(pick_product_code) || { echo "AWS Zero Trust Reference Architecture with VM-Series Lab Deployment Failed!"; exit 1; }
    echo "Using VM-Series Marketplace product code ${PRODUCT_CODE}"

    # Deploy resources
    echo "Deploying Resources required for Palo Alto Networks Reference Architecture for Zero Trust with VM-Series on AWS"
    if ! terraform apply -auto-approve -var="fw_product_code=[\"${PRODUCT_CODE}\"]"; then
        echo "AWS Zero Trust Reference Architecture with VM-Series Lab Deployment Failed!"
        exit 1
    fi

    FW_IP=$(terraform output -raw FIREWALL_IP_ADDRESS | sed 's#https://##')
    if ! wait_for_firewall; then
        echo "AWS Zero Trust Reference Architecture with VM-Series Lab Deployment Failed!"
        exit 1
    fi
    license_firewall

    echo "AWS Zero Trust Reference Architecture with VM-Series Lab Deployment Completed successfully!"
    echo "Firewall: https://${FW_IP} (admin / ${LAB_ADMIN_PASSWORD})"
    popd
}

install_prerequisites
install_terraform
deploy_vmseries_lab
