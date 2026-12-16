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

package controller

import (
	"context"
	"os"
	"path/filepath"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	. "github.com/onsi/ginkgo/v2"
	. "github.com/onsi/gomega"

	"k8s.io/apimachinery/pkg/runtime"
	"k8s.io/apimachinery/pkg/runtime/schema"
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
	"github.com/thequantaspace/tlm-platform/operators/tenant/internal/admission"
	"github.com/thequantaspace/tlm-platform/operators/tenant/internal/config"
	"github.com/thequantaspace/tlm-platform/operators/tenant/internal/ingress"
)

var (
	ctx        context.Context
	cancel     context.CancelFunc
	testEnv    *envtest.Environment
	cfg        *rest.Config
	k8sClient  client.Client
	reconciler *Reconciler
)

const testRootDomain = "tenants.example.test"

var testGateway = ingress.GatewayRef{Namespace: "gateway-system", Name: "shared", Listener: "https"}

func TestControllers(t *testing.T) {
	RegisterFailHandler(Fail)
	RunSpecs(t, "Tenant controller suite")
}

var _ = BeforeSuite(func() {
	logf.SetLogger(zap.New(zap.WriteTo(GinkgoWriter), zap.UseDevMode(true)))
	ctx, cancel = context.WithCancel(context.Background())

	Expect(tlmv1alpha1.AddToScheme(scheme.Scheme)).To(Succeed())

	testEnv = &envtest.Environment{
		CRDDirectoryPaths: []string{
			filepath.Join("..", "..", "..", "..", "config", "crd", "bases"),
			filepath.Join("testdata", "crds"),
		},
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

	startManager(0)
})

var _ = AfterSuite(func() {
	stopManager()
	cancel()
	Expect(testEnv.Stop()).To(Succeed())
})

// stopManager stops the running manager and waits until it has stopped.
var stopManager = func() {}

// startManager starts a fresh manager and Reconciler, as a new operator pod would: everything it
// knows comes from the API server. deletionBlockedAfter zero keeps the default.
func startManager(deletionBlockedAfter time.Duration) {
	GinkgoHelper()
	mgr, err := ctrl.NewManager(cfg, ctrl.Options{
		Scheme:     scheme.Scheme,
		Metrics:    metricsserver.Options{BindAddress: "0"},
		Cache:      CacheOptions(),
		Client:     ClientOptions(),
		Controller: ctrlconfig.Controller{SkipNameValidation: new(true)},
	})
	Expect(err).NotTo(HaveOccurred())

	reconciler = &Reconciler{
		Client:    &faultClient{Client: mgr.GetClient()},
		APIReader: mgr.GetAPIReader(),
		Scheme:    mgr.GetScheme(),
		Mapper:    mgr.GetRESTMapper(),
		Config: config.Config{
			RootDomain: testRootDomain,
			Plans: config.Plans{
				tlmv1alpha1.PlanFree:         {"replicas": int64(1), keySize: map[string]any{keyTier: "small"}},
				tlmv1alpha1.PlanSubscription: {"replicas": int64(2), keySize: map[string]any{keyTier: "large", "burst": true}},
			},
			ReadinessKinds: []schema.GroupKind{{Group: groupExample, Kind: "Gadget"}},
		},
		Gateway:              testGateway,
		Resync:               testResync,
		Recorder:             mgr.GetEventRecorder(FieldOwner),
		DeletionBlockedAfter: deletionBlockedAfter,
	}
	collector = DeletingCollector{Reader: mgr.GetClient()}
	mctx, mcancel := context.WithCancel(ctx)
	Expect(admission.IndexSubdomain(mctx, mgr.GetFieldIndexer())).To(Succeed())
	Expect(reconciler.SetupWithManager(mgr)).To(Succeed())

	done := make(chan struct{})
	go func() {
		defer GinkgoRecover()
		defer close(done)
		Expect(mgr.Start(mctx)).To(Succeed())
	}()
	stopManager = func() {
		mcancel()
		<-done
	}
}

// restartManager replaces the running manager with a fresh one.
func restartManager(deletionBlockedAfter time.Duration) {
	GinkgoHelper()
	stopManager()
	startManager(deletionBlockedAfter)
}

// collector reports tlm_tenants_deleting from the running manager's cache.
var collector DeletingCollector

// faults holds the API errors the suite's Reconciler meets, and counts its ExtendedNamespace deletes.
var faults faultState

type faultState struct {
	// patchTenant maps a Tenant name to the error every metadata patch of it returns.
	patchTenant sync.Map
	// applyEN maps an ExtendedNamespace name to the error every apply of it returns.
	applyEN sync.Map
	// enDeletes maps an ExtendedNamespace name to the number of delete calls for it.
	enDeletes sync.Map
}

func (f *faultState) deletesOf(name string) int32 {
	if v, ok := f.enDeletes.Load(name); ok {
		return v.(*atomic.Int32).Load()
	}
	return 0
}

// faultClient is the Reconciler's client with the faults applied.
type faultClient struct {
	client.Client
}

func (c *faultClient) Patch(ctx context.Context, obj client.Object, p client.Patch, opts ...client.PatchOption) error {
	if t, ok := obj.(*tlmv1alpha1.Tenant); ok {
		if err, ok := faults.patchTenant.Load(t.Name); ok {
			return err.(error)
		}
	}
	return c.Client.Patch(ctx, obj, p, opts...)
}

func (c *faultClient) Apply(ctx context.Context, obj runtime.ApplyConfiguration, opts ...client.ApplyOption) error {
	if u, ok := obj.(interface {
		GetKind() string
		GetName() string
	}); ok && u.GetKind() == "ExtendedNamespace" {
		if err, ok := faults.applyEN.Load(u.GetName()); ok {
			return err.(error)
		}
	}
	return c.Client.Apply(ctx, obj, opts...)
}

func (c *faultClient) Delete(ctx context.Context, obj client.Object, opts ...client.DeleteOption) error {
	if en, ok := obj.(*tlmv1alpha1.ExtendedNamespace); ok {
		v, _ := faults.enDeletes.LoadOrStore(en.Name, &atomic.Int32{})
		v.(*atomic.Int32).Add(1)
	}
	return c.Client.Delete(ctx, obj, opts...)
}

// firstEnvTestBinaryDir returns the first directory under bin/k8s, or "" when none exists.
func firstEnvTestBinaryDir() string {
	dir := filepath.Join("..", "..", "..", "..", "bin", "k8s")
	entries, err := os.ReadDir(dir)
	if err != nil || len(entries) == 0 {
		return ""
	}
	return filepath.Join(dir, entries[0].Name())
}
