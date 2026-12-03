#!/bin/bash

exec > >(tee /var/log/user-data.log|logger -t user-data -s 2>/dev/console) 2>&1

# Update hostname for better identification
sudo hostname victim

# Updating yum repositories
sudo yum update -y

# Installing Docker
sudo amazon-linux-extras install docker -y

# Starting Docker
sudo service docker start
sudo systemctl enable docker
sudo usermod -a -G docker ec2-user
sudo docker info

# Downloading and Running the Vulnerable App Server Demo App
sudo docker container run -itd --restart always --name vul-app-1 -p 8080:8080 \
    --add-host att-svr:10.2.1.100 \
    us-central1-docker.pkg.dev/panw-utd-public-cloud/utd-public-images/utd-cnsp/log4j-victim:1.0
    
# Wait
sleep 20

# Update the domain name of the attack server
sudo docker exec vul-app-1 /bin/sh -c 'echo "10.2.1.100 att-svr" >> /etc/hosts'

# Run a docker container that's got js.html & phishing.html
docker run -d -p 80:80 --restart always --name url-filtering-demo us-central1-docker.pkg.dev/panw-utd-public-cloud/utd-public-images/utd-aws/vm-series:url-filtering

