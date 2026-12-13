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
	"flag"
	"os"

	"k8s.io/apimachinery/pkg/runtime"
	utilruntime "k8s.io/apimachinery/pkg/util/runtime"
	clientgoscheme "k8s.io/client-go/kubernetes/scheme"
	ctrl "sigs.k8s.io/controller-runtime"
	"sigs.k8s.io/controller-runtime/pkg/healthz"
	"sigs.k8s.io/controller-runtime/pkg/log/zap"
	metricsserver "sigs.k8s.io/controller-runtime/pkg/metrics/server"

	tlmv1alpha1 "github.com/thequantaspace/tlm-platform/api/v1alpha1"
	"github.com/thequantaspace/tlm-platform/operators/tenant/internal/config"
	"github.com/thequantaspace/tlm-platform/operators/tenant/internal/controller"
	"github.com/thequantaspace/tlm-platform/operators/tenant/internal/ingress"
)

func main() {
	var probeAddr, metricsAddr string
	var leaderElect bool
	var opts config.Options
	flag.StringVar(&probeAddr, "health-probe-bind-address", ":8081", "Address the health probe endpoint binds to.")
	flag.StringVar(&metricsAddr, "metrics-bind-address", "0", "Address the metrics endpoint binds to; 0 disables it.")
	flag.BoolVar(&leaderElect, "leader-elect", false, "Enable leader election for the manager.")
	flag.StringVar(&opts.ConfigFile, "config-file", "/etc/tlm-tenant/config.yaml", "Path of the configuration file.")
	flag.StringVar(&opts.RootDomain, "root-domain", os.Getenv("TLM_ROOT_DOMAIN"),
		"Root domain of tenant hosts; overrides the file's rootDomain when set. Defaults to $TLM_ROOT_DOMAIN.")
	flag.StringVar(&opts.GatewayName, "gateway-name", "tlm-gateway", "Name of the shared Gateway.")
	flag.StringVar(&opts.GatewayNamespace, "gateway-namespace", "envoy-gateway-system", "Namespace of the shared Gateway.")
	flag.StringVar(&opts.GatewayListener, "gateway-listener", "https", "Gateway listener that tenant routes attach to.")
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
		Scheme:                 scheme,
		Metrics:                metricsserver.Options{BindAddress: metricsAddr},
		HealthProbeBindAddress: probeAddr,
		LeaderElection:         leaderElect,
		LeaderElectionID:       "tenant.tlm.quantaspace.com",
		Cache:                  controller.CacheOptions(),
		Client:                 controller.ClientOptions(),
	})
	if err != nil {
		setupLog.Error(err, "creating manager")
		os.Exit(1)
	}

	reconciler := &controller.Reconciler{
		Client:    mgr.GetClient(),
		APIReader: mgr.GetAPIReader(),
		Scheme:    mgr.GetScheme(),
		Mapper:    mgr.GetRESTMapper(),
		Config:    cfg,
		Gateway: ingress.GatewayRef{
			Namespace: opts.GatewayNamespace, Name: opts.GatewayName, Listener: opts.GatewayListener,
		},
	}
	if err := reconciler.SetupWithManager(mgr); err != nil {
		setupLog.Error(err, "setting up controller")
		os.Exit(1)
	}
	if err := mgr.AddHealthzCheck("healthz", healthz.Ping); err != nil {
		setupLog.Error(err, "adding healthz check")
		os.Exit(1)
	}
	if err := mgr.AddReadyzCheck("readyz", healthz.Ping); err != nil {
		setupLog.Error(err, "adding readyz check")
		os.Exit(1)
	}

	setupLog.Info("starting manager", "rootDomain", cfg.RootDomain, "readinessKinds", len(cfg.ReadinessKinds))
	if err := mgr.Start(ctrl.SetupSignalHandler()); err != nil {
		setupLog.Error(err, "running manager")
		os.Exit(1)
	}
}
