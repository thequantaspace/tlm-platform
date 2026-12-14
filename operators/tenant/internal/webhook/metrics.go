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
	"github.com/prometheus/client_golang/prometheus"
	"sigs.k8s.io/controller-runtime/pkg/metrics"
)

// controller-runtime counts a denial as HTTP 200, so we count admission outcomes ourselves. The
// labels are bounded: no Tenant or blueprint name, which goes in the denial log line instead.
var (
	admissionTotal = prometheus.NewCounterVec(prometheus.CounterOpts{
		Name: "tlm_webhook_admission_total",
		Help: "Admission requests the TLM validating webhooks answered, by kind, operation and whether they were allowed.",
	}, []string{"kind", "operation", "allowed"})
	denialsTotal = prometheus.NewCounterVec(prometheus.CounterOpts{
		Name: "tlm_webhook_denials_total",
		Help: "Denied admission requests by kind and broken rule; a request that breaks several rules counts once per rule.",
	}, []string{"kind", "rule"})
)

func init() {
	metrics.Registry.MustRegister(admissionTotal, denialsTotal)
}
