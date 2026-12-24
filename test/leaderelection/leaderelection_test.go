/*
Copyright 2026 The TLM Authors.

Licensed under the Apache License, Version 2.0 (the "License");
you may not use this file except in compliance with the License.
You may obtain a copy of the License at

    http://www.apache.org/licenses/LICENSE-2.0

Unless required by applicable law or agreed to in writing, software
distributed under the License is distributed on an "AS IS" BASIS,
WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
See the License for the specific language governing permissions and
limitations under the License.
*/

// Package leaderelection runs several replicas of each operator's real binary against envtest, with the
// arguments and the RBAC that config/ ships, and checks who reconciles, who serves and who takes over.
package leaderelection

import (
	"bytes"
	"context"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/tls"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/json"
	"encoding/pem"
	"errors"
	"fmt"
	"io"
	"math/big"
	"net"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"slices"
	"strings"
	"sync"
	"syscall"
	"testing"
	"time"

	admissionv1 "k8s.io/api/admission/v1"
	appsv1 "k8s.io/api/apps/v1"
	coordinationv1 "k8s.io/api/coordination/v1"
	corev1 "k8s.io/api/core/v1"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/apis/meta/v1/unstructured"
	"k8s.io/apimachinery/pkg/runtime"
	"k8s.io/apimachinery/pkg/types"
	utilyaml "k8s.io/apimachinery/pkg/util/yaml"
	"k8s.io/client-go/kubernetes/scheme"
	"sigs.k8s.io/controller-runtime/pkg/client"
	"sigs.k8s.io/controller-runtime/pkg/envtest"
	"sigs.k8s.io/yaml"

	tlmv1alpha1 "github.com/thequantaspace/tlm-platform/api/v1alpha1"
)

const (
	operatorNamespace = "tlm-system"
	// stopLimit and crashLimit bound the time until a standby leads.
	stopLimit  = 15 * time.Second
	crashLimit = 45 * time.Second
	// minLeaseDuration is how long a leader that lost the API server may take to exit: controller-runtime's
	// retry period, renew deadline and release attempt (2 + 10 + 10 s).
	minLeaseDuration = 22 * time.Second
	wait             = 60 * time.Second
	poll             = 100 * time.Millisecond
	tenantWebhook    = "/validate-tlm-quantaspace-com-v1alpha1-tenant"
)

var (
	repoRoot = filepath.Join("..", "..")
	testEnv  *envtest.Environment
	k8s      client.Client
)

func TestMain(m *testing.M) { os.Exit(run(m)) }

func run(m *testing.M) int {
	testEnv = &envtest.Environment{
		CRDDirectoryPaths: []string{
			filepath.Join(repoRoot, "config", "crd", "bases"),
			filepath.Join(repoRoot, "operators", "tenant", "internal", "controller", "testdata", "crds"),
			filepath.Join(repoRoot, "operators", "extended-namespace", "internal", "controller", "testdata", "crds"),
		},
		ErrorIfCRDPathMissing: true,
	}
	if os.Getenv("KUBEBUILDER_ASSETS") == "" {
		if dirs, _ := filepath.Glob(filepath.Join(repoRoot, "bin", "k8s", "*")); len(dirs) > 0 {
			testEnv.BinaryAssetsDirectory = dirs[0]
		}
	}
	if err := errors.Join(tlmv1alpha1.AddToScheme(scheme.Scheme), startEnv()); err != nil {
		fmt.Fprintln(os.Stderr, err)
		return 1
	}
	code := m.Run()
	if err := testEnv.Stop(); err != nil {
		fmt.Fprintln(os.Stderr, err)
		return 1
	}
	return code
}

func startEnv() error {
	cfg, err := testEnv.Start()
	if err != nil {
		return err
	}
	if k8s, err = client.New(cfg, client.Options{Scheme: scheme.Scheme}); err != nil {
		return err
	}
	return k8s.Create(context.Background(), &corev1.Namespace{ObjectMeta: metav1.ObjectMeta{Name: operatorNamespace}})
}

func TestTenantOperator(t *testing.T) {
	t.Parallel()
	certs := certDir(t)
	configFile := filepath.Join(t.TempDir(), "config.yaml")
	cm := &corev1.ConfigMap{}
	readYAML(t, filepath.Join("config", "tenant", "operator-config.yaml"), cm)
	if err := os.WriteFile(configFile, []byte(cm.Data["config.yaml"]), 0o600); err != nil {
		t.Fatal(err)
	}
	failover(t, operator{
		name:  "tenant",
		lease: "tenant.tlm.quantaspace.com",
		args: []string{"--config-file=" + configFile, "--webhook-cert-dir=" + certs, "--client-cert-dir=" + certs,
			"--metrics-bind-address=0"},
		serves: true,
		// The tenant controller's first writes for a Tenant are its finalizer and its ExtendedNamespace.
		reconciles: func(ctx context.Context, name string) error {
			tenant := newTenant(name)
			if err := k8s.Create(ctx, tenant); client.IgnoreAlreadyExists(err) != nil {
				return err
			}
			if err := k8s.Get(ctx, client.ObjectKeyFromObject(tenant), tenant); err != nil {
				return err
			}
			if !slices.Contains(tenant.Finalizers, tlmv1alpha1.TenantFinalizer) {
				return errors.New("the Tenant has no cleanup finalizer yet")
			}
			return k8s.Get(ctx, types.NamespacedName{Name: name}, &tlmv1alpha1.ExtendedNamespace{})
		},
	})
}

func TestExtendedNamespaceOperator(t *testing.T) {
	t.Parallel()
	failover(t, operator{
		name:  "extended-namespace",
		lease: "extended-namespace.tlm.quantaspace.com",
		reconciles: func(ctx context.Context, name string) error {
			name = "ens-" + name
			ens := &tlmv1alpha1.ExtendedNamespace{
				ObjectMeta: metav1.ObjectMeta{Name: name},
				Spec:       tlmv1alpha1.ExtendedNamespaceSpec{TenantName: name, Plan: tlmv1alpha1.PlanFree},
			}
			if err := k8s.Create(ctx, ens); client.IgnoreAlreadyExists(err) != nil {
				return err
			}
			return k8s.Get(ctx, types.NamespacedName{Name: "tenant-" + name}, &corev1.Namespace{})
		},
	})
}

type operator struct {
	name, lease string
	// args are appended to the Deployment's own, so they override them.
	args []string
	// serves is set for the operator with a webhook server.
	serves bool
	// reconciles creates an object of this name, if it's missing, and returns nil once it was reconciled.
	reconciles func(ctx context.Context, name string) error

	// bin and kubeconfig are set by failover.
	bin, kubeconfig string
}

// failover checks three replicas: one leads, a stopped leader hands over at once, and a killed one is
// replaced when its Lease expires. It then checks a local run without leader election.
func failover(t *testing.T, op operator) {
	installRBAC(t, op.name)
	op.bin, op.kubeconfig = buildOperator(t, op.name), serviceAccountKubeconfig(t, op.name)
	shipped := deploymentArgs(t, op.name)
	// One replica runs on the flag's default, which must elect too.
	byDefault := slices.DeleteFunc(slices.Clone(shipped), func(a string) bool {
		return strings.HasPrefix(a, "--leader-elect=")
	})
	inNamespace := "--leader-election-namespace=" + operatorNamespace
	replicas := []*replica{
		startReplica(t, op, "0", append(byDefault, inNamespace)...),
		startReplica(t, op, "1", append(shipped, inNamespace)...),
		startReplica(t, op, "2", append(shipped, inNamespace)...),
	}
	for _, r := range replicas {
		eventually(t, r.id+" Ready", r.ready)
	}
	leader := soleLeader(t, replicas)
	eventually(t, "the leader to reconcile", func() error { return op.reconciles(t.Context(), "first") })
	for _, r := range replicas {
		if line := r.unstructuredLine(); line != "" {
			t.Errorf("%s logs a line that is not JSON: %s", r.id, line)
		}
	}
	eventually(t, "a leader election event", func() error { return leaderEvent(t.Context(), op.lease) })
	if op.serves {
		for _, r := range replicas {
			if err := r.deniesUnknownFeature(); err != nil {
				t.Errorf("%s (leader: %t): %v", r.id, r == leader, err)
			}
			eventually(t, r.id+" watching its serving and client certificates", r.watchesCertificates)
			if r != leader && r.leads() {
				t.Errorf("%s leads, so this did not test a standby", r.id)
			}
		}
	}

	stopped := time.Now()
	if err := leader.stop(syscall.SIGTERM); err != nil {
		t.Errorf("the leader exited with %v after SIGTERM, want 0", err)
	}
	replicas = without(replicas, leader)
	leader = soleLeader(t, replicas)
	took := time.Since(stopped)
	t.Logf("%s: a standby led %s after SIGTERM to the leader", op.name, took.Round(time.Millisecond))
	if took >= stopLimit {
		t.Errorf("the hand-over took %s, want under %s: the leader did not release its Lease", took, stopLimit)
	}
	eventually(t, "the second leader to reconcile", func() error { return op.reconciles(t.Context(), "second") })

	killed := time.Now()
	_ = leader.stop(syscall.SIGKILL)
	replicas = without(replicas, leader)
	if op.serves {
		if err := replicas[0].deniesUnknownFeature(); err != nil {
			t.Errorf("with no leader, the standby's webhook: %v", err)
		}
		if replicas[0].leads() {
			t.Error("the standby led before the webhook answered, so this did not test a time without a leader")
		}
	}
	soleLeader(t, replicas)
	took = time.Since(killed)
	t.Logf("%s: a standby led %s after SIGKILL to the leader", op.name, took.Round(time.Millisecond))
	if took >= crashLimit {
		t.Errorf("the takeover took %s, want under %s", took, crashLimit)
	}
	eventually(t, "the third leader to reconcile", func() error { return op.reconciles(t.Context(), "third") })
	if err := replicas[0].ready(); err != nil {
		t.Errorf("the last replica: %v", err)
	}

	if err := replicas[0].stop(syscall.SIGTERM); err != nil {
		t.Errorf("the last replica exited with %v after SIGTERM, want 0", err)
	}
	local := startReplica(t, op, "local", append(shipped, "--leader-elect=false")...)
	eventually(t, "the local run to start its workers", func() error {
		if !local.leads() {
			return errors.Join(errors.New("no workers"), local.ready())
		}
		return nil
	})
	eventually(t, "the local run to reconcile", func() error { return op.reconciles(t.Context(), "local") })
	if holder := getLease(t, op).Spec.HolderIdentity; holder != nil && *holder != "" {
		t.Errorf("%s holds the Lease, but the only replica runs without leader election", *holder)
	}
}

// soleLeader waits for a replica to run its controllers and for the Lease to have a holder, and checks that
// no other replica runs any.
func soleLeader(t *testing.T, replicas []*replica) *replica {
	t.Helper()
	var leaders []*replica
	eventually(t, "a leader", func() error {
		leaders = nil
		for _, r := range replicas {
			if r.leads() {
				leaders = append(leaders, r)
			}
		}
		if len(leaders) == 0 {
			return errors.New("no replica runs its controllers")
		}
		return nil
	})
	if len(leaders) != 1 {
		t.Fatalf("%d replicas run controllers, want 1", len(leaders))
	}
	lease := getLease(t, leaders[0].op)
	holder, seconds := lease.Spec.HolderIdentity, lease.Spec.LeaseDurationSeconds
	if holder == nil || *holder == "" || seconds == nil {
		t.Fatalf("Lease %s has no holder or no duration while %s leads", lease.Name, leaders[0].id)
	}
	if d := time.Duration(*seconds) * time.Second; d <= minLeaseDuration {
		t.Errorf("Lease %s lasts %s, want more than %s", lease.Name, d, minLeaseDuration)
	}
	return leaders[0]
}

func getLease(t *testing.T, op operator) *coordinationv1.Lease {
	t.Helper()
	lease := &coordinationv1.Lease{}
	if err := k8s.Get(t.Context(), types.NamespacedName{Namespace: operatorNamespace, Name: op.lease}, lease); err != nil {
		t.Fatal(err)
	}
	return lease
}

func leaderEvent(ctx context.Context, lease string) error {
	list := &corev1.EventList{}
	if err := k8s.List(ctx, list, client.InNamespace(operatorNamespace)); err != nil {
		return err
	}
	for _, e := range list.Items {
		if e.Reason == "LeaderElection" && e.InvolvedObject.Name == lease {
			return nil
		}
	}
	return fmt.Errorf("no LeaderElection event for Lease %s in %s", lease, operatorNamespace)
}

// replica is one running process of an operator.
type replica struct {
	op                 operator
	id                 string
	probePort, webhook int
	cmd                *exec.Cmd
	log                *syncBuffer
	exited             chan struct{}
	exitErr            error
}

func buildOperator(t *testing.T, name string) string {
	t.Helper()
	bin := filepath.Join(t.TempDir(), "manager")
	build := exec.CommandContext(t.Context(), "go", "build", "-o", bin, "./operators/"+name)
	build.Dir = repoRoot
	if out, err := build.CombinedOutput(); err != nil {
		t.Fatalf("building %s: %v\n%s", name, err, out)
	}
	return bin
}

// startReplica runs the operator with these arguments, then with the ones the test needs.
func startReplica(t *testing.T, op operator, id string, args ...string) *replica {
	t.Helper()
	r := &replica{
		op: op, id: op.name + "-" + id, probePort: freePort(t), webhook: freePort(t),
		log: &syncBuffer{}, exited: make(chan struct{}),
	}
	args = append(slices.Clone(args), "--kubeconfig="+op.kubeconfig,
		fmt.Sprintf("--health-probe-bind-address=127.0.0.1:%d", r.probePort))
	if op.serves {
		args = append(args, fmt.Sprintf("--webhook-port=%d", r.webhook))
	}
	r.cmd = exec.Command(op.bin, append(args, op.args...)...) //nolint:gosec // our own binary
	r.cmd.Stdout, r.cmd.Stderr = r.log, r.log
	if err := r.cmd.Start(); err != nil {
		t.Fatal(err)
	}
	go func() {
		r.exitErr = r.cmd.Wait()
		close(r.exited)
	}()
	t.Cleanup(func() {
		_ = r.stop(syscall.SIGKILL)
		if t.Failed() {
			t.Logf("log of %s:\n%s", r.id, r.log)
		}
	})
	return r
}

// stop signals the process and waits until it has exited.
func (r *replica) stop(sig os.Signal) error {
	_ = r.cmd.Process.Signal(sig)
	<-r.exited
	return r.exitErr
}

// leads reports whether the replica has started its controllers' workers.
func (r *replica) leads() bool { return strings.Contains(r.log.String(), "Starting workers") }

// watchesCertificates returns nil once the replica reloads both its serving and its client certificate on renewal.
func (r *replica) watchesCertificates() error {
	if n := strings.Count(r.log.String(), "Starting certificate poll+watcher"); n != 2 {
		return fmt.Errorf("%d certificate watchers run, want 2", n)
	}
	return nil
}

// unstructuredLine returns a complete log line that is not JSON, or "". client-go logs the election itself.
func (r *replica) unstructuredLine() string {
	lines := strings.Split(r.log.String(), "\n")
	for _, line := range lines[:len(lines)-1] {
		if !json.Valid([]byte(line)) {
			return line
		}
	}
	return ""
}

func (r *replica) ready() error {
	select {
	case <-r.exited:
		return fmt.Errorf("%s exited: %w", r.id, r.exitErr)
	default:
	}
	res, err := http.Get(fmt.Sprintf("http://127.0.0.1:%d/readyz", r.probePort))
	if err != nil {
		return err
	}
	defer func() { _ = res.Body.Close() }()
	if res.StatusCode != http.StatusOK {
		return fmt.Errorf("%s /readyz: %s", r.id, res.Status)
	}
	return nil
}

// deniesUnknownFeature sends this replica's webhook a Tenant that only the catalog rule refuses.
func (r *replica) deniesUnknownFeature() error {
	tenant := newTenant("denied")
	tenant.TypeMeta = metav1.TypeMeta{APIVersion: tlmv1alpha1.GroupVersion.String(), Kind: "Tenant"}
	tenant.Spec.Features = map[string]tlmv1alpha1.FeatureSpec{"no-such-feature": {}}
	raw, err := json.Marshal(tenant)
	if err != nil {
		return err
	}
	review, err := json.Marshal(admissionv1.AdmissionReview{
		TypeMeta: metav1.TypeMeta{APIVersion: admissionv1.SchemeGroupVersion.String(), Kind: "AdmissionReview"},
		Request: &admissionv1.AdmissionRequest{
			UID: "1", Name: tenant.Name, Operation: admissionv1.Create,
			Kind:     metav1.GroupVersionKind(tlmv1alpha1.GroupVersion.WithKind("Tenant")),
			Resource: metav1.GroupVersionResource(tlmv1alpha1.GroupVersion.WithResource("tenants")),
			Object:   runtime.RawExtension{Raw: raw},
		},
	})
	if err != nil {
		return err
	}
	c := &http.Client{Transport: &http.Transport{
		DisableKeepAlives: true,
		TLSClientConfig:   &tls.Config{InsecureSkipVerify: true}, //nolint:gosec // our own process on loopback
	}}
	url := fmt.Sprintf("https://127.0.0.1:%d%s", r.webhook, tenantWebhook)
	res, err := c.Post(url, "application/json", bytes.NewReader(review))
	if err != nil {
		return err
	}
	defer func() { _ = res.Body.Close() }()
	body, err := io.ReadAll(res.Body)
	if err != nil {
		return err
	}
	out := &admissionv1.AdmissionReview{}
	if err := json.Unmarshal(body, out); err != nil || out.Response == nil {
		return fmt.Errorf("%s: %s", res.Status, body)
	}
	if out.Response.Allowed || !strings.Contains(out.Response.Result.Message, "no-such-feature") {
		return fmt.Errorf("want a denial that names no-such-feature, got %s", body)
	}
	return nil
}

func newTenant(name string) *tlmv1alpha1.Tenant {
	return &tlmv1alpha1.Tenant{
		ObjectMeta: metav1.ObjectMeta{Name: name},
		Spec: tlmv1alpha1.TenantSpec{
			DisplayName: name, Subdomain: name, Plan: tlmv1alpha1.PlanFree,
			Admin: tlmv1alpha1.TenantAdmin{FirstName: "Ada", LastName: "Lovelace", Email: "admin@example.com"},
		},
	}
}

// deploymentArgs are the manager's arguments in config/<name>/manager.yaml.
func deploymentArgs(t *testing.T, name string) []string {
	t.Helper()
	d := &appsv1.Deployment{}
	readYAML(t, filepath.Join("config", name, "manager.yaml"), d)
	return d.Spec.Template.Spec.Containers[0].Args
}

// installRBAC creates the operator's shipped roles and bindings.
func installRBAC(t *testing.T, name string) {
	t.Helper()
	for _, file := range []string{"role.yaml", "role_binding.yaml"} {
		data, err := os.ReadFile(filepath.Join(repoRoot, "config", name, "rbac", file))
		if err != nil {
			t.Fatal(err)
		}
		dec := utilyaml.NewYAMLOrJSONDecoder(bytes.NewReader(data), 4096)
		for {
			obj := &unstructured.Unstructured{}
			if err := dec.Decode(obj); errors.Is(err, io.EOF) {
				break
			} else if err != nil {
				t.Fatal(err)
			}
			if len(obj.Object) == 0 {
				continue
			}
			if err := k8s.Create(t.Context(), obj); err != nil {
				t.Fatal(err)
			}
		}
	}
}

// serviceAccountKubeconfig authenticates as the operator's ServiceAccount, so only its shipped RBAC applies.
func serviceAccountKubeconfig(t *testing.T, name string) string {
	t.Helper()
	user, err := testEnv.AddUser(envtest.User{
		Name:   fmt.Sprintf("system:serviceaccount:%s:tlm-%s-operator", operatorNamespace, name),
		Groups: []string{"system:serviceaccounts", "system:serviceaccounts:" + operatorNamespace, "system:authenticated"},
	}, nil)
	if err != nil {
		t.Fatal(err)
	}
	data, err := user.KubeConfig()
	if err != nil {
		t.Fatal(err)
	}
	path := filepath.Join(t.TempDir(), "kubeconfig")
	if err := os.WriteFile(path, data, 0o600); err != nil {
		t.Fatal(err)
	}
	return path
}

// certDir holds one self-signed certificate as tls.crt, tls.key and ca.crt.
func certDir(t *testing.T) string {
	t.Helper()
	key, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	tmpl := &x509.Certificate{
		SerialNumber: big.NewInt(1), Subject: pkix.Name{CommonName: "leader election test"},
		NotBefore: time.Now().Add(-time.Hour), NotAfter: time.Now().Add(time.Hour),
		IsCA: true, BasicConstraintsValid: true, IPAddresses: []net.IP{net.IPv4(127, 0, 0, 1)},
	}
	der, err := x509.CreateCertificate(rand.Reader, tmpl, tmpl, &key.PublicKey, key)
	if err != nil {
		t.Fatal(err)
	}
	keyDER, err := x509.MarshalPKCS8PrivateKey(key)
	if err != nil {
		t.Fatal(err)
	}
	certPEM := pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: der})
	dir := t.TempDir()
	for file, data := range map[string][]byte{
		"tls.crt": certPEM, "ca.crt": certPEM,
		"tls.key": pem.EncodeToMemory(&pem.Block{Type: "PRIVATE KEY", Bytes: keyDER}),
	} {
		if err := os.WriteFile(filepath.Join(dir, file), data, 0o600); err != nil {
			t.Fatal(err)
		}
	}
	return dir
}

func readYAML(t *testing.T, path string, into any) {
	t.Helper()
	data, err := os.ReadFile(filepath.Join(repoRoot, path))
	if err != nil {
		t.Fatal(err)
	}
	if err := yaml.Unmarshal(data, into); err != nil {
		t.Fatalf("%s: %v", path, err)
	}
}

func freePort(t *testing.T) int {
	t.Helper()
	l, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _ = l.Close() }()
	return l.Addr().(*net.TCPAddr).Port
}

func eventually(t *testing.T, what string, f func() error) {
	t.Helper()
	var err error
	for deadline := time.Now().Add(wait); time.Now().Before(deadline); time.Sleep(poll) {
		if err = f(); err == nil {
			return
		}
	}
	t.Fatalf("waited %s for %s: %v", wait, what, err)
}

func without(replicas []*replica, gone *replica) []*replica {
	return slices.DeleteFunc(slices.Clone(replicas), func(r *replica) bool { return r == gone })
}

// syncBuffer is a bytes.Buffer that a process writes while the test reads.
type syncBuffer struct {
	mu  sync.Mutex
	buf bytes.Buffer
}

func (b *syncBuffer) Write(p []byte) (int, error) {
	b.mu.Lock()
	defer b.mu.Unlock()
	return b.buf.Write(p)
}

func (b *syncBuffer) String() string {
	b.mu.Lock()
	defer b.mu.Unlock()
	return b.buf.String()
}
