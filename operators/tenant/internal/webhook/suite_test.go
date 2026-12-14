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

package webhook

import (
	"context"
	"crypto/tls"
	"net"
	"os"
	"path/filepath"
	"strconv"
	"testing"
	"time"

	. "github.com/onsi/ginkgo/v2"
	. "github.com/onsi/gomega"

	corev1 "k8s.io/api/core/v1"
	"k8s.io/client-go/kubernetes/scheme"
	"k8s.io/client-go/rest"
	ctrl "sigs.k8s.io/controller-runtime"
	"sigs.k8s.io/controller-runtime/pkg/client"
	"sigs.k8s.io/controller-runtime/pkg/envtest"
	logf "sigs.k8s.io/controller-runtime/pkg/log"
	"sigs.k8s.io/controller-runtime/pkg/log/zap"
	metricsserver "sigs.k8s.io/controller-runtime/pkg/metrics/server"
	ctrlwebhook "sigs.k8s.io/controller-runtime/pkg/webhook"
	"sigs.k8s.io/yaml"

	tlmv1alpha1 "github.com/thequantaspace/tlm-platform/api/v1alpha1"
	"github.com/thequantaspace/tlm-platform/operators/tenant/internal/admission"
	"github.com/thequantaspace/tlm-platform/operators/tenant/internal/config"
)

var (
	ctx       context.Context
	cancel    context.CancelFunc
	testEnv   *envtest.Environment
	k8sClient client.Client
	// cached reads through the manager's cache, as the webhook does.
	cached     client.Client
	cacheReady *CacheReadiness
	repoRoot   = filepath.Join("..", "..", "..", "..")
)

func TestWebhooks(t *testing.T) {
	RegisterFailHandler(Fail)
	RunSpecs(t, "Tenant operator webhook suite")
}

var _ = BeforeSuite(func() {
	logf.SetLogger(zap.New(zap.WriteTo(GinkgoWriter), zap.UseDevMode(true)))
	ctx, cancel = context.WithCancel(context.Background())
	SetDefaultEventuallyTimeout(20 * time.Second)
	SetDefaultEventuallyPollingInterval(50 * time.Millisecond)
	Expect(tlmv1alpha1.AddToScheme(scheme.Scheme)).To(Succeed())

	// envtest installs the raw generated configuration and points it at the local server.
	testEnv = &envtest.Environment{
		CRDDirectoryPaths:     []string{filepath.Join(repoRoot, "config", "crd", "bases")},
		ErrorIfCRDPathMissing: true,
		WebhookInstallOptions: envtest.WebhookInstallOptions{
			Paths: []string{filepath.Join(repoRoot, "config", "tenant", "webhook")},
		},
	}
	if dir := firstEnvTestBinaryDir(); dir != "" && os.Getenv("KUBEBUILDER_ASSETS") == "" {
		testEnv.BinaryAssetsDirectory = dir
	}
	cfg, err := testEnv.Start()
	Expect(err).NotTo(HaveOccurred())
	Expect(testEnv.WebhookInstallOptions.ValidatingWebhooks).To(HaveLen(1))

	k8sClient, err = client.New(cfg, client.Options{Scheme: scheme.Scheme})
	Expect(err).NotTo(HaveOccurred())

	startManager(cfg)
	installCatalog()
})

func startManager(cfg *rest.Config) {
	opts := testEnv.WebhookInstallOptions
	mgr, err := ctrl.NewManager(cfg, ctrl.Options{
		Scheme:  scheme.Scheme,
		Metrics: metricsserver.Options{BindAddress: "0"},
		WebhookServer: ctrlwebhook.NewServer(ctrlwebhook.Options{
			Host: opts.LocalServingHost, Port: opts.LocalServingPort, CertDir: opts.LocalServingCertDir,
		}),
	})
	Expect(err).NotTo(HaveOccurred())
	Expect(admission.IndexSubdomain(ctx, mgr.GetFieldIndexer())).To(Succeed())
	Expect(Setup(mgr, mgr.GetClient(), shippedPlans())).To(Succeed())
	cacheReady = &CacheReadiness{Cache: mgr.GetCache()}
	Expect(cacheReady.Check(nil)).To(MatchError(errCacheNotSynced))
	Expect(mgr.Add(cacheReady)).To(Succeed())
	cached = mgr.GetClient()

	go func() {
		defer GinkgoRecover()
		Expect(mgr.Start(ctx)).To(Succeed())
	}()

	addr := net.JoinHostPort(opts.LocalServingHost, strconv.Itoa(opts.LocalServingPort))
	Eventually(func() error {
		conn, err := tls.DialWithDialer(&net.Dialer{Timeout: time.Second}, "tcp", addr, &tls.Config{InsecureSkipVerify: true}) //nolint:gosec // test dial to the local webhook
		if err != nil {
			return err
		}
		return conn.Close()
	}).Should(Succeed())
	Eventually(func() error { return cacheReady.Check(nil) }).Should(Succeed())
	Expect(mgr.GetWebhookServer().StartedChecker()(nil)).To(Succeed())
}

// shippedPlans reads the plan table from config/tenant/operator-config.yaml, as the operator does.
func shippedPlans() config.Plans {
	data, err := os.ReadFile(filepath.Join(repoRoot, "config", "tenant", "operator-config.yaml"))
	Expect(err).NotTo(HaveOccurred())
	cm := &corev1.ConfigMap{}
	Expect(yaml.Unmarshal(data, cm)).To(Succeed())
	c, err := config.Parse([]byte(cm.Data["config.yaml"]))
	Expect(err).NotTo(HaveOccurred())
	Expect(c.Plans).To(HaveKey(tlmv1alpha1.PlanFree))
	return c.Plans
}

var _ = AfterSuite(func() {
	cancel()
	Expect(testEnv.Stop()).To(Succeed())
})

func firstEnvTestBinaryDir() string {
	dir := filepath.Join(repoRoot, "bin", "k8s")
	entries, err := os.ReadDir(dir)
	if err != nil || len(entries) == 0 {
		return ""
	}
	return filepath.Join(dir, entries[0].Name())
}
