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
	"context"
	"time"

	"github.com/prometheus/client_golang/prometheus"
	logf "sigs.k8s.io/controller-runtime/pkg/log"
	"sigs.k8s.io/controller-runtime/pkg/metrics"
)

// Steps, the step label of the metrics and logs.
const (
	stepSmokeCheck  = "smoke_check"
	stepProvision   = "provision"
	stepReissue     = "reissue"
	stepInvite      = "invite"
	stepAdminStatus = "admin_status"
	stepResend      = "resend"
)

// The counter carries tenant, about 18 series per Tenant (6 steps by 3 results). Reconcile drops a
// Tenant's series once the Tenant is gone (forgetTenant), so they're bounded by the platform's own size.
var (
	stepsTotal = prometheus.NewCounterVec(prometheus.CounterOpts{
		Name: "tlm_onboarding_steps_total",
		Help: "Onboarding hook calls and smoke checks by Tenant, step and result (success, rejected, unavailable).",
	}, []string{"tenant", "step", "result"})
	stepDuration = prometheus.NewHistogramVec(prometheus.HistogramOpts{
		Name:    "tlm_onboarding_step_duration_seconds",
		Help:    "Duration of onboarding hook calls and smoke checks by step.",
		Buckets: []float64{0.01, 0.05, 0.1, 0.25, 0.5, 1, 2.5, 5, 10},
	}, []string{"step"})
)

func init() {
	metrics.Registry.MustRegister(stepsTotal, stepDuration)
}

// forgetTenant deletes every series of a deleted Tenant, so a re-created Tenant of the same name
// starts from zero.
func forgetTenant(name string) {
	stepsTotal.DeletePartialMatch(prometheus.Labels{"tenant": name})
}

// step times and counts one call, and logs its outcome with the step, blueprint and HTTP status.
// The log never carries a request, a response, a token or spec.admin.
func (p *pass) step(ctx context.Context, step, bp string, call func(context.Context) error) error {
	start := time.Now()
	err := call(ctx)
	result := resultOf(err)
	stepDuration.WithLabelValues(step).Observe(time.Since(start).Seconds())
	stepsTotal.WithLabelValues(p.t.Name, step, result).Inc()
	log := logf.FromContext(ctx).WithValues("step", step, "result", result, "blueprint", bp)
	if status := StatusOf(err); status != 0 {
		log = log.WithValues("httpStatus", status)
	}
	if err != nil {
		log.Info("onboarding step failed", "error", err.Error())
		return err
	}
	log.Info("onboarding step succeeded")
	return nil
}
