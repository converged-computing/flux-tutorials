#!/bin/bash

# Install AWS client
python3 -m pip install awscli --break-system-packages

# Wait for the count to be up
while [[ $(aws ec2 describe-instances --region ${region} --filters "Name=tag:selector,Values=${selector_name}-selector" | jq .Reservations[].Instances[].NetworkInterfaces[].PrivateIpAddresses[].PrivateDnsName | wc -l) -ne ${desired_size} ]]
do
   echo "Desired count not reached, sleeping."
   sleep 10
done
found_count=$(aws ec2 describe-instances --region ${region} --filters "Name=tag:selector,Values=${selector_name}-selector" | jq .Reservations[].Instances[].NetworkInterfaces[].PrivateIpAddress | wc -l)
echo "Desired count $found_count is reached"

# Update the flux config files with our hosts - we need the ones from hostname
hosts=$(aws ec2 describe-instances --region ${region} --filters "Name=tag:selector,Values=${selector_name}-selector" | jq -r .Reservations[].Instances[].NetworkInterfaces[].PrivateIpAddresses[].PrivateDnsName)

# Hack them together into comma separated list, also get the lead broker
NODELIST=""
lead_broker=""
for host in $hosts; do
   barehost=$(python3 -c "print('$host'.split('.')[0])")
   if [[ "$NODELIST" == "" ]]; then
      NODELIST=$barehost
      lead_broker=$barehost
   else
      NODELIST=$NODELIST,$barehost
   fi
done

# Generate the flux resource file
# This is just in case it exists
sudo rm -rf /etc/flux/system/R
flux R encode --hosts=$NODELIST --local > R
sudo mv R /etc/flux/system/R
sudo chown ubuntu /etc/flux/system/R

# Figure out the lead broker, the first in the list
echo "The lead broker is $lead_broker"
host=$(hostname)
echo "The host is $host"

# Make the run directories in case not made yet
sudo mkdir -p /run/flux
mkdir -p /home/ubuntu/run/flux
sudo chown -R ubuntu /run/flux

# Write updated broker.toml
cat <<EOF | tee /tmp/broker.toml
# Flux needs to know the path to the IMP executable
[exec]
imp = "/usr/libexec/flux/flux-imp"

# Allow users other than the instance owner (guests) to connect to Flux
# Optionally, root may be given "owner privileges" for convenience
[access]
allow-guest-user = true
allow-root-owner = true

# Point to resource definition generated with flux-R(1).
# Uncomment to exclude nodes (e.g. mgmt, login), from eligibility to run jobs.
#
# scheduling is the STATIC scheduling graph: the full JGF of nodes, cores and
# the qdevice vertices, generated below from this same R before the broker
# restart. fluxion receives it whole through resource.acquire and nothing
# ever mutates it, which retires the populate step and both of its corruption
# modes (racing populates; growing the graph under live allocations). The
# feasibility module bootstraps from notify, which carries this same graph.
# Do NOT switch to [sched-fluxion-resource] load-file: with load-file set the
# module never subscribes to resource.acquire, so rank up/down marking stops.
[resource]
path = "/etc/flux/system/R"
scheduling = "/etc/flux/system/scheduling.json"

# Point to shared network certificate generated flux-keygen(1).
# Define the network endpoints for Flux's tree based overlay network
# and inform Flux of the hostnames that will start flux-broker(1).
[bootstrap]
curve_cert = "/etc/flux/system/curve.cert"

# ubuntu does not have eth0
default_port = 8050
default_bind = "tcp://${ethernet_device}:%p"
default_connect = "tcp://%h:%p"
# This one sometimes is needed
# default_connect = "tcp://%h.ec2.internal:%p"

# Rank 0 is the TBON parent of all brokers unless explicitly set with
# parent directives.
# The actual ip addresses (for both) need to be added to /etc/hosts
# of each VM for now.
hosts = [
   { host = NODELIST },
]
# Speed up detection of crashed network peers (system default is around 20m)
[tbon]
tcp_user_timeout = "2m"
EOF

sudo mkdir -p /etc/flux/system/conf.d

# Replace in hostlist
sed -i 's/NODELIST/"'"$NODELIST"'"/g' /tmp/broker.toml
sudo mv /tmp/broker.toml /etc/flux/system/conf.d/broker.toml

# Write new service file
cat <<EOF | tee /tmp/flux.service
[Unit]
Description=Flux message broker
Wants=munge.service

[Service]
Type=notify
NotifyAccess=main
TimeoutStopSec=90
KillMode=mixed
ExecStart=/bin/bash -c '\
  XDG_RUNTIME_DIR=/run/user/$UID \
  DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/$UID/bus \
  /usr/bin/flux broker \
  --config-path=/etc/flux/system/conf.d \
  -Scron.directory=/etc/flux/system/cron.d \
  -Srundir=/home/ubuntu/run/flux \
  -Sstatedir=/var/lib/flux \
  -Slocal-uri=local:///home/ubuntu/run/flux/local \
  -Slog-stderr-level=6 \
  -Slog-stderr-mode=local \
  -Sbroker.rc2_none \
  -Sbroker.quorum=1 \
  -Sbroker.exit-norestart=42 \
  -Sbroker.sd-notify=1 \
  -Scontent.restore=auto'
SyslogIdentifier=flux
ExecReload=/usr/bin/flux config reload
LimitMEMLOCK=infinity
TasksMax=infinity
LimitNPROC=infinity
Restart=always
RestartSec=5s
RestartPreventExitStatus=42
SuccessExitStatus=42
User=ubuntu
RuntimeDirectory=flux
RuntimeDirectoryMode=0755
StateDirectory=flux
StateDirectoryMode=0700
PermissionsStartOnly=true
# ExecStartPre=/usr/bin/loginctl enable-linger flux
# ExecStartPre=bash -c 'systemctl start user@$(id -u flux).service'

#
# Delegate cgroup control to user flux, so that systemd doesn't reset
#  cgroups for flux initiated processes, and to allow (some) cgroup
#  manipulation as user flux.
#
Delegate=yes

[Install]
WantedBy=multi-user.target
EOF
sudo mv /tmp/flux.service /lib/systemd/system/flux.service

echo "=== rebuild flux-sched ==="
sudo rm -rf /opt/flux-sched
sudo git clone --depth 1 -b hold https://github.com/vsoch/flux-sched /opt/flux-sched
sudo chown -R ubuntu:ubuntu /opt/flux-sched
cd /opt/flux-sched

# a depth-1 clone has no tags, so the git-describe version is a bare hash,
# PROJECT_VERSION comes out empty, and cmake dies in resource/CMakeLists.txt
# ("set_target_properties called with incorrect number of arguments"). The
# escape hatch CMakeLists documents is a flux-sched.ver file.
echo "0.60.0" > flux-sched.ver

# no prefix on purpose, cmake forces it to flux-core's prefix
cmake -B build                                                    # watch for "using /usr"
make -C build -j"$(nproc)"                                        # no >/dev/null
sudo make -C build install
sudo ldconfig

# flux-quantum branch and qrmi
rm -rf /opt/flux-quantum
sudo git clone --depth 1 -b braket-hybrid https://github.com/converged-computing/flux-quantum /opt/flux-quantum
chown -R ubuntu:ubuntu /opt/flux-quantum

# the campaign lives in its own repo, as a sibling: the runner finds the
# software checkout (and its example app) at ../flux-quantum
rm -rf /opt/flux-quantum-experiments
sudo git clone --depth 1 https://github.com/converged-computing/flux-quantum-experiments /opt/flux-quantum-experiments
chown -R ubuntu:ubuntu /opt/flux-quantum-experiments
ln -sfn /opt/flux-quantum/examples/qrmi/ibm-run.sh /usr/local/bin/ibm-run

echo "=== build the jobtap plugin ==="
make -C /opt/flux-quantum/flux_quantum/jobtap \
    || echo "WARNING the jobtap plugin did not build, admission control will be absent"

# somewhere the job manager will find it without an absolute path
sudo mkdir -p /etc/flux/system/jobtap
sudo cp /opt/flux-quantum/flux_quantum/jobtap/quantum.so /etc/flux/system/jobtap/ 2>/dev/null \
    || echo "WARNING no quantum.so to install"

echo "=== python deps, before anything imports flux.job ==="
# flux-core's python bindings import ply (flux.constraint.parser) and the
# image's python does not ship it, so without this every flux.job import
# dies, the scheduling-graph generation below included
sudo apt-get install -y -qq python3-ply \
    || sudo flux python -m pip install --break-system-packages ply

# the braket path of the experiments. --ignore-installed because pip cannot
# uninstall debian-owned packages (typing_extensions carries no RECORD file)
sudo flux python -m pip install --break-system-packages --ignore-installed \
    boto3 amazon-braket-sdk \
    || echo "WARNING the braket sdk did not install, the braket path will not run"

# cores across the whole instance, which is what a pair is budgeted against
TOTAL_CORES=$(( $(nproc) * ${desired_size} ))
echo "=== instance has $TOTAL_CORES cores across ${desired_size} nodes ==="

cat <<EOF | tee /tmp/coschedule.toml
# Reserve for held jobs. Under fcfs a held job is skipped and never reserves,
# which is the one policy where coscheduling silently does not work.
[sched-fluxion-qmanager]
queue-policy = "coschedule"

# Admission control. A pair reserves its cores plus one for the scout, and a
# pair that would exceed the budget is rejected at submit rather than admitted
# and left waiting with a vendor session already open.
#
# preempt is deliberately absent (preempt = 1 enables it; the old
# preempt_after is gone and the plugin refuses to load with it). Enabled, the
# plugin cancels unprotected jobs to make room, and a cancelled job loses
# its work.
[job-manager]
plugins = [
{ load = "/etc/flux/system/jobtap/quantum.so", conf = { vendors = "ibm,braket,mock,ionq", protect_types = "qpu", total_cores = $TOTAL_CORES, reserve_cores = 0 } }
]
EOF
sudo mv /tmp/coschedule.toml /etc/flux/system/conf.d/coschedule.toml

echo "=== generate the static scheduling graph, before the broker starts ==="
# The full graph - real nodes and cores from R, plus qdevice_<vendor> -> qpu
# per vendor - written where [resource] scheduling points. Deterministic from
# R, so every node generates an identical file and no node waits on another.
# This replaces populate: the graph is complete before fluxion ever loads,
# and is never mutated afterwards.
flux python -m flux_quantum.schedjgf ibm braket mock ionq --qpus 4 \
    --from-r /etc/flux/system/R --output /tmp/scheduling.json \
    || echo "WARNING could not generate the scheduling graph; quantum submits will be refused"
sudo mv /tmp/scheduling.json /etc/flux/system/scheduling.json
sudo chown ubuntu /etc/flux/system/scheduling.json

echo "=== reload so the config takes ==="
# See the README.md for commands how to set this manually without systemd
sudo systemctl daemon-reload
sudo systemctl restart flux.service
sudo systemctl status flux.service

# The broker's socket is where -Slocal-uri put it, not the compiled-in
# default, and every client below needs to be told. Then wait for rc1 to
# finish: the broker is "active" milliseconds before modules are loaded.
export FLUX_URI=local:///home/ubuntu/run/flux/local
for _ in $(seq 1 60); do
    flux module list >/dev/null 2>&1 && break
    sleep 2
done
flux module list >/dev/null 2>&1 || echo "WARNING the broker never answered on $FLUX_URI"

# The broker answering is NOT fluxion being loaded: rc1 loads modules after
# the broker starts serving, and one boot had the verify steps race it and
# lose. The sched modules live on rank 0 only, so only wait for them there.
if [ "$(flux getattr rank 2>/dev/null)" = "0" ]; then
    for _ in $(seq 1 60); do
        flux module list 2>/dev/null | grep -q sched-fluxion-qmanager && break
        sleep 2
    done
    flux module list 2>/dev/null | grep -q sched-fluxion-qmanager \
        || echo "WARNING fluxion never finished loading"
fi

echo "=== verify ==="
flux module list | grep -E "fluxion|sched" || echo "WARNING fluxion is not loaded"
flux jobtap list | grep -q quantum \
    && echo "  jobtap plugin loaded" \
    || echo "WARNING the quantum jobtap plugin did not load, check flux dmesg"
flux config get sched-fluxion-qmanager.queue-policy 2>/dev/null \
    || echo "WARNING could not read back the queue policy"

echo "=== verify the vendor devices arrived with the scheduling graph ==="
# There is no populate step: the qdevice vertices are part of the static
# scheduling graph the broker was configured with above, and fluxion received
# them through resource.acquire when it loaded. sched-fluxion-feasibility
# stays LOADED: it bootstraps its own copy from the notify stream, which
# carries the same initial graph, qdevices included (the old add_subgraph
# feeding existed only because notify never carries GROWN subgraphs, and
# nothing grows any more). The fluxion modules live on rank 0 only.
if [ "$(flux getattr rank 2>/dev/null)" = "0" ]; then
    flux python -c "
import flux
from flux_quantum import graph
g = graph.get_live_graph(flux.Flux())
orphans = graph.orphaned_vendors(g)
assert not orphans, 'orphaned qdevices: {}'.format(orphans)
vendors = graph.vendors_present(g)
assert {'ibm', 'braket', 'mock', 'ionq'} <= vendors, vendors
print('  qdevices in the graph:', ' '.join(sorted(vendors)))
" || echo "WARNING the scheduling graph is missing qdevices; quantum submits will be refused"
else
    echo "  not rank 0, the fluxion graph lives on the lead broker"
fi

# Just sanity check we own everything still
sudo chown -R $USER /home/ubuntu

# These won't take from the build
echo "export LD_LIBRARY_PATH=/opt/amazon/efa/lib:\$LD_LIBRARY_PATH" >> /home/ubuntu/.bashrc
echo "export PATH=/opt/amazon/openmpi/bin:\$PATH" >> /home/ubuntu/.bashrc

# interactive shells need the socket path too (exported for this script
# right after the broker restart, where the mystery of it "not taking" was
# simply that it used to be set after the clients that needed it)
echo "export FLUX_URI=local:///home/ubuntu/run/flux/local" >> /home/ubuntu/.bashrc

# Try librdmacm
sudo sysctl net.ipv4.conf.all.accept_local=1
sudo mknod /dev/infiniband/rdma_cm c 231 255
sudo chmod oug+w /dev/infiniband/rdma_cm

# qrmi serves only the ibm backend (qiskit + the IBM runtime); braket, ionq
# and mock need none of it, so a failure here costs exactly one vendor. Every
# node runs this script, so one local install covers the cluster. It needs
# python 3.11 or newer, and --ignore-installed because pip cannot uninstall
# debian-owned packages.
echo "=== qrmi (the ibm backend only) ==="
if sudo flux python -m pip install --break-system-packages --ignore-installed "qrmi[ibm]"; then
    flux python -c "
import qrmi, qiskit
from qrmi import ResourceType
print('qrmi ok', qrmi.__file__)
print('qiskit', qiskit.__version__)
print('types', [a for a in dir(ResourceType) if not a.startswith(chr(95))])"
else
    echo "WARNING qrmi did not install, so the ibm backend will not work here."
    echo "WARNING python is $(flux python -c 'import sys; print(sys.version.split()[0])'), 3.11+ is required; otherwise see pip's error above."
    echo "WARNING braket, ionq and mock are unaffected."
fi

flux python -c "from flux_quantum.cli import QuantumCLIPlugin; print('flux_quantum ok')"

sudo tee /usr/local/bin/flux-quantum-smoke >/dev/null <<'EOF'
#!/bin/bash
# thin wrapper: the test itself lives with the code it tests
exec /opt/flux-quantum/tests/integration/test-system-instance.sh "$@"
EOF
sudo chmod +x /usr/local/bin/flux-quantum-smoke

# Install ibmcloud interface
curl -fsSL https://clis.cloud.ibm.com/install/linux | sudo sh

# How to run
# flux alloc -N2 --exclusive bash /opt/flux-quantum/tests/integration/test-mock-e2e.sh

chmod +x /opt/flux-quantum/examples/qrmi/ibm-run.sh
ln -sf /opt/flux-quantum/examples/qrmi/ibm-run.sh /usr/local/bin/ibm-run

# install rootless docker and start usernetes
# this needs to be run interactively.
sudo chown -R ubuntu /home/ubuntu

# One line says whether this boot is usable, and names what is not:
#   grep BOOT-VERDICT /var/log/cloud-init-output.log
echo "=== boot verdict ==="
failed=""
flux module list 2>/dev/null | grep -qE "fluxion|sched" || failed="$failed fluxion"
flux jobtap list 2>/dev/null | grep -q quantum || failed="$failed jobtap"
[ "$(flux config get sched-fluxion-qmanager.queue-policy 2>/dev/null)" = "coschedule" ] \
    || failed="$failed queue-policy"
flux python -c "import flux.job" 2>/dev/null || failed="$failed flux-python-bindings"
flux python -c "import flux_quantum.cli" 2>/dev/null || failed="$failed flux_quantum"
flux python -c "import boto3" 2>/dev/null || failed="$failed boto3"
# the running fluxion must be the one built THIS boot: the AMI's stale build
# is detectable by a marker string only the hold branch carries, and a stale
# build passed this verdict silently once already
strings /usr/lib/flux/modules/sched-fluxion-feasibility.so 2>/dev/null \
    | grep -q "feasibility.add_subgraph" || failed="$failed fluxion-stale-build"
# the static scheduling graph took: the vendor devices are in the live graph
flux python -c "
import flux
from flux_quantum import graph
g = graph.get_live_graph(flux.Flux())
raise SystemExit(0 if any(n['metadata']['type'] == 'qdevice_braket'
                          for n in g['nodes']) else 1)
" 2>/dev/null || failed="$failed scheduling-graph"
[ -s /etc/flux/system/scheduling.json ] || failed="$failed scheduling-json-missing"
if [ -z "$failed" ]; then
    echo "BOOT-VERDICT: OK"
else
    echo "BOOT-VERDICT: FAILED:$failed"
fi
