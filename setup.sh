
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

# Marketplace listings to try, in order of preference. A new CloudShare account
# is usually subscribed to only one of them, and launching from a listing the
# account isn't subscribed to fails with OptInRequired.
FW_PRODUCT_CODES="e9yfvyj3uag5uo5j2hjikv74n hd44w1chf26uv4p52cdynb2o 6njl1pau431dv1qxipg63mvah"

# Print the first VM-Series product code this account can launch for the
# fw_version in security-vpc.auto.tfvars. Uses EC2 dry-run launches, which
# create nothing. Must run from terraform/vmseries.
function pick_product_code() {
    local token subnet fw_version pc ami
    token=$(curl -sX PUT http://169.254.169.254/latest/api/token -H "X-aws-ec2-metadata-token-ttl-seconds: 300")
    md() { curl -s -H "X-aws-ec2-metadata-token: $token" "http://169.254.169.254/latest/meta-data/$1"; }
    export AWS_DEFAULT_REGION=$(md placement/region)
    subnet=$(md "network/interfaces/macs/$(md mac)/subnet-id")
    fw_version=$(grep -oP '^fw_version\s*=\s*"\K[^"]+' security-vpc.auto.tfvars)

    for pc in $FW_PRODUCT_CODES; do
        ami=$(aws ec2 describe-images --owners aws-marketplace \
              --filters "Name=product-code,Values=$pc" "Name=name,Values=PA-VM-AWS-${fw_version}*" \
              --query 'sort_by(Images,&CreationDate)[-1].ImageId' --output text)
        [ -z "$ami" ] || [ "$ami" = "None" ] && continue
        if aws ec2 run-instances --dry-run --image-id "$ami" --instance-type m5.xlarge \
               --subnet-id "$subnet" 2>&1 | grep -q DryRunOperation; then
            echo "$pc"
            return 0
        fi
        echo "Product code $pc ($ami): account not subscribed, trying next" >&2
    done
    echo "No subscribed VM-Series listing has PAN-OS ${fw_version} in ${AWS_DEFAULT_REGION}" >&2
    return 1
}

# PAN-OS 12.1 ignores mgmt-interface-swap on the firewall's first boot, so the
# management interface comes up on the data ENI and can't be reached. Wait for
# the first boot to finish, then stop and start the firewall once; on the
# second boot the swap is applied.
function restart_firewall_once() {
    local token region fw_id
    token=$(curl -sX PUT http://169.254.169.254/latest/api/token -H "X-aws-ec2-metadata-token-ttl-seconds: 300")
    region=$(curl -s -H "X-aws-ec2-metadata-token: $token" http://169.254.169.254/latest/meta-data/placement/region)
    fw_id=$(aws ec2 describe-instances --region "$region" \
            --filters "Name=tag:Name,Values=*vmseries01" Name=instance-state-name,Values=running \
            --query 'Reservations[].Instances[].InstanceId' --output text)
    [ -z "$fw_id" ] && { echo "Firewall instance not found, skipping restart"; return 1; }

    # The first boot is done once PAN-OS management requests a DHCP lease
    echo "Waiting for firewall ${fw_id} to finish its first boot (up to 45 minutes)"
    for i in $(seq 1 90); do
        aws ec2 get-console-output --region "$region" --instance-id "$fw_id" --latest \
            --output text --query Output 2>/dev/null | grep -q 'DHCP: new ip' && break
        sleep 30
    done

    echo "Restarting firewall ${fw_id} so the management interface swap takes effect"
    aws ec2 stop-instances --region "$region" --instance-ids "$fw_id" >/dev/null
    aws ec2 wait instance-stopped --region "$region" --instance-ids "$fw_id"
    aws ec2 start-instances --region "$region" --instance-ids "$fw_id" >/dev/null
    aws ec2 wait instance-running --region "$region" --instance-ids "$fw_id"
    echo "Firewall ${fw_id} restarted"
}

function deploy_vmseries_lab() {
    # Assuming that this setup script is being run from the cloned github repo, changing the current working directory to one from where Terraform will deploy the lab resources.
    SCRIPT_DIR=$(dirname -- "$(readlink -f -- "$0")")
    # pushd "${SCRIPT_DIR}/terraform/vmseries"
    pushd /home/ec2-user/aws-vm-series/terraform/vmseries

    # Initialize terraform
    echo "Initializing directory for lab resource deployment"
    terraform init

    # Pick a Marketplace listing this account is subscribed to
    PRODUCT_CODE=$(pick_product_code) || { echo "AWS Zero Trust Reference Architecture with VM-Series Lab Deployment Failed!"; exit 1; }
    echo "Using VM-Series Marketplace product code ${PRODUCT_CODE}"

    # Deploy resources
    echo "Deploying Resources required for Palo Alto Networks Reference Architecture for Zero Trust with VM-Series on AWS"
    terraform apply -auto-approve -var="fw_product_code=[\"${PRODUCT_CODE}\"]"

    if [ $? -eq 0 ]; then
        restart_firewall_once
        echo "AWS Zero Trust Reference Architecture with VM-Series Lab Deployment Completed successfully!"
    else
        echo "AWS Zero Trust Reference Architecture with VM-Series Lab Deployment Failed!"
        exit 1
    fi
    popd
}

install_prerequisites
install_terraform
deploy_vmseries_lab

