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

package onboarding

import (
	"bytes"
	"context"
	"io"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"

	. "github.com/onsi/ginkgo/v2"
	. "github.com/onsi/gomega"

	"k8s.io/client-go/kubernetes/scheme"
	"k8s.io/client-go/rest"
	ctrl "sigs.k8s.io/controller-runtime"
	"sigs.k8s.io/controller-runtime/pkg/client"
	ctrlconfig "sigs.k8s.io/controller-runtime/pkg/config"
	"sigs.k8s.io/controller-runtime/pkg/envtest"
	logf "sigs.k8s.io/controller-runtime/pkg/log"
	"sigs.k8s.io/controller-runtime/pkg/log/zap"
	metricsserver "sigs.k8s.io/controller-runtime/pkg/metrics/server"

	tlmv1alpha1 "github.com/thequantaspace/tlm-platform/api/v1alpha1"
	"github.com/thequantaspace/tlm-platform/operators/tenant/internal/controller"
)

var (
	ctx       context.Context
	cancel    context.CancelFunc
	testEnv   *envtest.Environment
	cfg       *rest.Config
	k8sClient client.Client
	// logs holds every log line the operator wrote in this suite, for the log-hygiene check.
	logs = &syncBuffer{}
)

const testRootDomain = "tenants.example.test"

func TestOnboarding(t *testing.T) {
	RegisterFailHandler(Fail)
	RunSpecs(t, "Tenant onboarding suite")
}

var _ = BeforeSuite(func() {
	// Development mode logs at debug level, so the hygiene check sees the V(1) lines too.
	logf.SetLogger(zap.New(zap.WriteTo(io.MultiWriter(GinkgoWriter, logs)), zap.UseDevMode(true)))
	ctx, cancel = context.WithCancel(context.Background())
	Expect(tlmv1alpha1.AddToScheme(scheme.Scheme)).To(Succeed())

	testEnv = &envtest.Environment{
		CRDDirectoryPaths:     []string{filepath.Join("..", "..", "..", "..", "config", "crd", "bases")},
		ErrorIfCRDPathMissing: true,
	}
	if dir := firstEnvTestBinaryDir(); dir != "" && os.Getenv("KUBEBUILDER_ASSETS") == "" {
		testEnv.BinaryAssetsDirectory = dir
	}
	var err error
	cfg, err = testEnv.Start()
	Expect(err).NotTo(HaveOccurred())
	k8sClient, err = client.New(cfg, client.Options{Scheme: scheme.Scheme})
	Expect(err).NotTo(HaveOccurred())
})

var _ = AfterSuite(func() {
	// We stop the control plane first, so a failing check below can't leave etcd and
	// kube-apiserver running.
	cancel()
	Expect(testEnv.Stop()).To(Succeed())

	By("checking that no log line of any spec holds the admin's details, a token or a setup link")
	out := logs.String()
	if ranNoStep(out) {
		// A focused run of specs that call no hook (NoProvisionHook, SecretConflict, an early
		// resend) logs no step at all, so there is no step line to find. We still check that the
		// controller's own lines reached the sink, and the full run checks for a step line.
		By("skipping the step-line check: a focused run in which no onboarding step ran")
		Expect(out).To(ContainSubstring(`"controller": "`+ControllerName+`"`), "the check saw the operator's logs")
	} else {
		Expect(out).To(ContainSubstring("onboarding step succeeded"), "the check saw the operator's logs")
	}
	for _, v := range []string{testAdmin.Email, testAdmin.FirstName, testAdmin.LastName, "someone-else", "tok-", "token="} {
		Expect(out).NotTo(ContainSubstring(v), "a log line holds %q", v)
	}
})

// ranNoStep reports whether this run was narrowed to some specs and logged no onboarding step,
// succeeded or failed. A full run always logs one.
func ranNoStep(out string) bool {
	suite, _ := GinkgoConfiguration()
	focused := len(suite.FocusStrings) > 0 || len(suite.FocusFiles) > 0 || len(suite.SkipStrings) > 0 ||
		len(suite.SkipFiles) > 0 || suite.LabelFilter != ""
	return focused && !strings.Contains(out, "onboarding step ")
}

// operator is one run of the tenant operator's onboarding controller, in a manager of its own.
type operator struct {
	hooks  *fakeHooks
	client *faultClient
	// pollMin and pollMax, when set, replace the suite's short poll bounds.
	pollMin, pollMax time.Duration
	stop             func()
}

// startOperator starts a fresh manager against app. Everything it knows comes from the API server
// and the app, never from an earlier operator.
func startOperator(app *fakeApp, setup ...func(*operator)) *operator {
	GinkgoHelper()
	opts := controller.ClientOptions()
	mgr, err := ctrl.NewManager(cfg, ctrl.Options{
		Scheme:     scheme.Scheme,
		Metrics:    metricsserver.Options{BindAddress: "0"},
		Client:     opts,
		Controller: ctrlconfig.Controller{SkipNameValidation: new(true)},
	})
	Expect(err).NotTo(HaveOccurred())
	c := &crash{}
	op := &operator{hooks: &fakeHooks{app: app, crash: c}, client: &faultClient{Client: mgr.GetClient(), crash: c}}
	for _, s := range setup {
		s(op)
	}
	r := &Reconciler{
		Client: op.client, APIReader: mgr.GetAPIReader(), Hooks: op.hooks,
		Recorder: mgr.GetEventRecorder(managedBy), RootDomain: testRootDomain,
		PollMin: 200 * time.Millisecond, PollMax: time.Second,
	}
	if op.pollMin > 0 {
		r.PollMin, r.PollMax = op.pollMin, op.pollMax
	}
	Expect(r.SetupWithManager(mgr)).To(Succeed())

	mctx, mcancel := context.WithCancel(ctx)
	done := make(chan struct{})
	go func() {
		defer GinkgoRecover()
		defer close(done)
		Expect(mgr.Start(mctx)).To(Succeed())
	}()
	var once sync.Once
	op.stop = func() {
		once.Do(func() {
			c.trip()
			mcancel()
			<-done
		})
	}
	DeferCleanup(op.stop)
	return op
}

// syncBuffer is a bytes.Buffer safe for the manager's goroutines.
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

func firstEnvTestBinaryDir() string {
	dir := filepath.Join("..", "..", "..", "..", "bin", "k8s")
	entries, err := os.ReadDir(dir)
	if err != nil || len(entries) == 0 {
		return ""
	}
	return filepath.Join(dir, entries[0].Name())
}
