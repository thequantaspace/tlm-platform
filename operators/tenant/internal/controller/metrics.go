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
	"time"

	"github.com/prometheus/client_golang/prometheus"
	"k8s.io/apimachinery/pkg/api/meta"
	"sigs.k8s.io/controller-runtime/pkg/client"
	"sigs.k8s.io/controller-runtime/pkg/controller/controllerutil"
	logf "sigs.k8s.io/controller-runtime/pkg/log"
	"sigs.k8s.io/controller-runtime/pkg/metrics"

	tlmv1alpha1 "github.com/thequantaspace/tlm-platform/api/v1alpha1"
	"github.com/thequantaspace/tlm-platform/operators/tenant/internal/rollup"
)

// deletionDuration is observed once per completed cleanup, from the deletionTimestamp to the
// finalizer's removal. It carries no Tenant label.
var deletionDuration = prometheus.NewHistogram(prometheus.HistogramOpts{
	Name:    "tlm_tenant_deletion_duration_seconds",
	Help:    "Time from a Tenant's deletionTimestamp to the removal of the tlm.quantaspace.com/cleanup finalizer.",
	Buckets: []float64{5, 10, 30, 60, 120, 300, 600, 1800, 3600},
})

func init() {
	metrics.Registry.MustRegister(deletionDuration)
}

// Values of the state label of tlm_tenants_deleting.
const (
	deletingInProgress = "in_progress"
	deletingBlocked    = "blocked"
)

var deletingDesc = prometheus.NewDesc("tlm_tenants_deleting",
	"Tenants being deleted, by state: in_progress, or blocked once a deletion has waited longer than --deletion-blocked-after.",
	[]string{"state"}, nil)

// scrapeTimeout bounds the cache read of one scrape.
const scrapeTimeout = 5 * time.Second

// DeletingCollector reports tlm_tenants_deleting from the stored TenantReady reasons of the Tenants
// that still carry our finalizer, at scrape time, so it is right after a restart without any state of
// its own.
type DeletingCollector struct {
	// Reader lists Tenants, from the manager's cache.
	Reader client.Reader
}

// Describe implements prometheus.Collector.
func (c DeletingCollector) Describe(ch chan<- *prometheus.Desc) { ch <- deletingDesc }

// Collect implements prometheus.Collector.
func (c DeletingCollector) Collect(ch chan<- prometheus.Metric) {
	ctx, cancel := context.WithTimeout(context.Background(), scrapeTimeout)
	defer cancel()
	list := &tlmv1alpha1.TenantList{}
	if err := c.Reader.List(ctx, list); err != nil {
		// An invalid metric would fail the whole /metrics scrape; we leave this one gauge out instead.
		logf.Log.WithName("metrics").Error(err, "listing Tenants for tlm_tenants_deleting")
		return
	}
	counts := map[string]float64{deletingInProgress: 0, deletingBlocked: 0}
	for i := range list.Items {
		t := &list.Items[i]
		if t.DeletionTimestamp.IsZero() || !controllerutil.ContainsFinalizer(t, tlmv1alpha1.TenantFinalizer) {
			// Without our finalizer, our cleanup is done, even while another finalizer holds the Tenant.
			continue
		}
		ready := meta.FindStatusCondition(t.Status.Conditions, tlmv1alpha1.TenantConditionTenantReady)
		switch {
		case ready != nil && ready.Reason == rollup.ReasonDeletionBlocked:
			counts[deletingBlocked]++
		case ready != nil && ready.Reason == rollup.ReasonDeleting:
			counts[deletingInProgress]++
		}
	}
	for state, n := range counts {
		ch <- prometheus.MustNewConstMetric(deletingDesc, prometheus.GaugeValue, n, state)
	}
}
