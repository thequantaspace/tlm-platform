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

package main

import (
	"crypto/tls"
	"flag"
	"os"
	"time"

	"k8s.io/apimachinery/pkg/runtime"
	utilruntime "k8s.io/apimachinery/pkg/util/runtime"
	clientgoscheme "k8s.io/client-go/kubernetes/scheme"
	ctrl "sigs.k8s.io/controller-runtime"
	"sigs.k8s.io/controller-runtime/pkg/healthz"
	"sigs.k8s.io/controller-runtime/pkg/log/zap"
	ctrlmetrics "sigs.k8s.io/controller-runtime/pkg/metrics"
	"sigs.k8s.io/controller-runtime/pkg/metrics/filters"
	metricsserver "sigs.k8s.io/controller-runtime/pkg/metrics/server"
	ctrlwebhook "sigs.k8s.io/controller-runtime/pkg/webhook"

	tlmv1alpha1 "github.com/thequantaspace/tlm-platform/api/v1alpha1"
	"github.com/thequantaspace/tlm-platform/operators/tenant/internal/admission"
	"github.com/thequantaspace/tlm-platform/operators/tenant/internal/config"
	"github.com/thequantaspace/tlm-platform/operators/tenant/internal/controller"
	"github.com/thequantaspace/tlm-platform/operators/tenant/internal/ingress"
	"github.com/thequantaspace/tlm-platform/operators/tenant/internal/onboarding"
	"github.com/thequantaspace/tlm-platform/operators/tenant/internal/webhook"
)

// The metrics endpoint authenticates and authorizes every scrape.
// +kubebuilder:rbac:groups=authentication.k8s.io,resources=tokenreviews,verbs=create
// +kubebuilder:rbac:groups=authorization.k8s.io,resources=subjectaccessreviews,verbs=create

// Leader election holds a Lease and records its events in the operator's own namespace. It still records
// them through the core events API, not events.k8s.io.
// +kubebuilder:rbac:groups=coordination.k8s.io,resources=leases,verbs=get;list;watch,namespace=tlm-system
// +kubebuilder:rbac:groups=coordination.k8s.io,resources=leases,verbs=create;update;patch,namespace=tlm-system
// +kubebuilder:rbac:groups="",resources=events,verbs=create;patch,namespace=tlm-system

// tlsOptions apply to the webhook and metrics servers: TLS 1.3, and HTTP/1.1
// only, which keeps them clear of the HTTP/2 stream-reset CVEs.
func tlsOptions() []func(*tls.Config) {
	return []func(*tls.Config){func(c *tls.Config) {
		c.MinVersion = tls.VersionTLS13
		c.NextProtos = []string{"http/1.1"}
	}}
}

func main() {
	var probeAddr, metricsAddr, certDir, clientCertDir, gatewayAddress, leaderElectionNamespace string
	var webhookPort int
	var leaderElect bool
	var deletionBlockedAfter time.Duration
	var opts config.Options
	flag.StringVar(&probeAddr, "health-probe-bind-address", ":8081", "Address the health probe endpoint binds to.")
	flag.StringVar(&metricsAddr, "metrics-bind-address", "0",
		"Address the HTTPS metrics endpoint binds to; 0 disables it.")
	flag.IntVar(&webhookPort, "webhook-port", 9443, "Port the validating webhook server listens on.")
	flag.StringVar(&certDir, "webhook-cert-dir", "/tmp/k8s-webhook-server/serving-certs",
		"Directory holding tls.crt and tls.key, for the webhook server and the metrics endpoint.")
	flag.BoolVar(&leaderElect, "leader-elect", true,
		"Reconcile only while holding the leader Lease, so several replicas are safe; false for a local run.")
	flag.StringVar(&leaderElectionNamespace, "leader-election-namespace", "",
		"Namespace of the leader Lease; empty means the pod's own. Needed outside a cluster with --leader-elect.")
	flag.StringVar(&opts.ConfigFile, "config-file", "/etc/tlm-tenant/config.yaml", "Path of the configuration file.")
	flag.StringVar(&opts.RootDomain, "root-domain", os.Getenv("TLM_ROOT_DOMAIN"),
		"Root domain of tenant hosts; overrides the file's rootDomain when set. Defaults to $TLM_ROOT_DOMAIN.")
	flag.StringVar(&opts.GatewayName, "gateway-name", "tlm-gateway", "Name of the shared Gateway.")
	flag.StringVar(&opts.GatewayNamespace, "gateway-namespace", "envoy-gateway-system", "Namespace of the shared Gateway.")
	flag.StringVar(&opts.GatewayListener, "gateway-listener", "https", "Gateway listener that tenant routes attach to.")
	flag.StringVar(&clientCertDir, "client-cert-dir", "/etc/tlm-tenant-client-tls",
		"Directory holding tls.crt, tls.key and ca.crt: the client identity for onboarding hooks and the platform root.")
	flag.StringVar(&gatewayAddress, "gateway-address", "",
		"host:port of the shared Gateway's Service, dialled by the onboarding smoke check; empty dials <tenant host>:443.")
	flag.DurationVar(&deletionBlockedAfter, "deletion-blocked-after", controller.DefaultDeletionBlockedAfter,
		"How long a Tenant deletion may wait for its namespace before TenantReady reports DeletionBlocked.")
	zapOpts := zap.Options{}
	zapOpts.BindFlags(flag.CommandLine)
	flag.Parse()

	ctrl.SetLogger(zap.New(zap.UseFlagOptions(&zapOpts)))
	setupLog := ctrl.Log.WithName("setup")

	cfg, err := opts.Load()
	if err != nil {
		setupLog.Error(err, "loading configuration", "file", opts.ConfigFile)
		os.Exit(1)
	}

	scheme := runtime.NewScheme()
	utilruntime.Must(clientgoscheme.AddToScheme(scheme))
	utilruntime.Must(tlmv1alpha1.AddToScheme(scheme))

	mgr, err := ctrl.NewManager(ctrl.GetConfigOrDie(), ctrl.Options{
		Scheme: scheme,
		Metrics: metricsserver.Options{
			BindAddress:    metricsAddr,
			SecureServing:  true,
			FilterProvider: filters.WithAuthenticationAndAuthorization,
			CertDir:        certDir,
			TLSOpts:        tlsOptions(),
		},
		WebhookServer: ctrlwebhook.NewServer(ctrlwebhook.Options{
			Port:    webhookPort,
			CertDir: certDir,
			TLSOpts: tlsOptions(),
		}),
		HealthProbeBindAddress:  probeAddr,
		LeaderElection:          leaderElect,
		LeaderElectionID:        "tenant.tlm.quantaspace.com",
		LeaderElectionNamespace: leaderElectionNamespace,
		// A leader that can't reach the API server may take 2 + 10 + 10 s after its last renewal to exit: a retry
		// period, the renew deadline and the attempt to release. Its Lease must outlast that.
		LeaseDuration: new(25 * time.Second),
		// The manager releases once its work has stopped, or once its graceful timeout (30 s) has passed. Keep that
		// timeout above the pod's grace period, so work that doesn't stop is killed with the Lease still held.
		LeaderElectionReleaseOnCancel: true,
		Cache:                         controller.CacheOptions(),
		Client:                        controller.ClientOptions(),
	})
	if err != nil {
		setupLog.Error(err, "creating manager")
		os.Exit(1)
	}

	ctx := ctrl.SetupSignalHandler()
	if err := admission.IndexSubdomain(ctx, mgr.GetFieldIndexer()); err != nil {
		setupLog.Error(err, "indexing Tenants by subdomain")
		os.Exit(1)
	}

	reconciler := &controller.Reconciler{
		Client:    mgr.GetClient(),
		APIReader: mgr.GetAPIReader(),
		Scheme:    mgr.GetScheme(),
		Mapper:    mgr.GetRESTMapper(),
		Config:    cfg,
		Recorder:  mgr.GetEventRecorder(controller.FieldOwner),
		Gateway: ingress.GatewayRef{
			Namespace: opts.GatewayNamespace, Name: opts.GatewayName, Listener: opts.GatewayListener,
		},
		DeletionBlockedAfter: deletionBlockedAfter,
	}
	if err := reconciler.SetupWithManager(mgr); err != nil {
		setupLog.Error(err, "setting up controller")
		os.Exit(1)
	}
	if err := ctrlmetrics.Registry.Register(controller.DeletingCollector{Reader: mgr.GetClient()}); err != nil {
		setupLog.Error(err, "registering the deletion gauge")
		os.Exit(1)
	}
	if err := setupOnboarding(mgr, cfg.RootDomain, clientCertDir, gatewayAddress); err != nil {
		setupLog.Error(err, "setting up the onboarding controller")
		os.Exit(1)
	}
	if err := webhook.Setup(mgr, mgr.GetClient(), cfg.Plans); err != nil {
		setupLog.Error(err, "setting up webhooks")
		os.Exit(1)
	}
	cacheReady := &webhook.CacheReadiness{Cache: mgr.GetCache()}
	if err := mgr.Add(cacheReady); err != nil {
		setupLog.Error(err, "adding the cache readiness check")
		os.Exit(1)
	}
	if err := mgr.AddHealthzCheck("healthz", healthz.Ping); err != nil {
		setupLog.Error(err, "adding healthz check")
		os.Exit(1)
	}
	if err := mgr.AddReadyzCheck("webhook", mgr.GetWebhookServer().StartedChecker()); err != nil {
		setupLog.Error(err, "adding the webhook readyz check")
		os.Exit(1)
	}
	if err := mgr.AddReadyzCheck("cache", cacheReady.Check); err != nil {
		setupLog.Error(err, "adding the cache readyz check")
		os.Exit(1)
	}

	setupLog.Info("starting manager", "rootDomain", cfg.RootDomain, "readinessKinds", len(cfg.ReadinessKinds))
	if err := mgr.Start(ctx); err != nil {
		setupLog.Error(err, "running manager")
		os.Exit(1)
	}
}

// setupOnboarding adds the tenant-onboarding controller, with its own workqueue, and the watcher that
// reloads its client certificate on renewal.
func setupOnboarding(mgr ctrl.Manager, rootDomain, clientCertDir, gatewayAddress string) error {
	hooks, watcher, err := onboarding.NewHTTPClient(onboarding.ClientConfig{
		CertDir: clientCertDir, GatewayAddress: gatewayAddress,
	})
	if err != nil {
		return err
	}
	if err := mgr.Add(watcher); err != nil {
		return err
	}
	r := &onboarding.Reconciler{
		Client:     mgr.GetClient(),
		APIReader:  mgr.GetAPIReader(),
		Hooks:      hooks,
		Recorder:   mgr.GetEventRecorder(controller.FieldOwner),
		RootDomain: rootDomain,
	}
	return r.SetupWithManager(mgr)
}
