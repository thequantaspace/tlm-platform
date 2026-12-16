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

package rollup

import (
	"testing"

	. "github.com/onsi/gomega"

	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"

	tlmv1alpha1 "github.com/thequantaspace/tlm-platform/api/v1alpha1"
	"github.com/thequantaspace/tlm-platform/operators/tenant/internal/readiness"
)

func TestPhase(t *testing.T) {
	tenantReady := Condition(tlmv1alpha1.TenantConditionTenantReady, true, ReasonTenantReady, "", 1)
	tenantNotReady := Condition(tlmv1alpha1.TenantConditionTenantReady, false, ReasonServicesNotReady, "", 1)
	nsTrue := nsCond(true)
	nsFalse := nsCond(false)
	failingSvc := Condition(alphaServiceReady, false, readiness.ReasonIrreconcilable, "", 1)
	waitingSvc := Condition(alphaServiceReady, false, readiness.ReasonWorkloadsNotReady, "", 1)
	failedAdmin := Condition(tlmv1alpha1.TenantConditionAdminProvisioned, false, ReasonApplyFailed, "", 1)
	unknownFailure := metav1.Condition{Type: alphaServiceReady, Status: metav1.ConditionUnknown, Reason: ReasonApplyFailed}
	deleting := Condition(tlmv1alpha1.TenantConditionTenantReady, false, ReasonDeleting, "", 2)
	blocked := Condition(tlmv1alpha1.TenantConditionTenantReady, false, ReasonDeletionBlocked, "", 2)
	failedTenantReady := Condition(tlmv1alpha1.TenantConditionTenantReady, false, ReasonApplyFailed, "", 1)

	ready, degraded, pending, provisioning := tlmv1alpha1.TenantPhaseReady, tlmv1alpha1.TenantPhaseDegraded,
		tlmv1alpha1.TenantPhasePending, tlmv1alpha1.TenantPhaseProvisioning

	tests := []struct {
		name      string
		conds     []metav1.Condition
		prevPhase tlmv1alpha1.TenantPhase
		prevGen   int64
		gen       int64
		changed   bool
		want      tlmv1alpha1.TenantPhase
	}{
		{"TenantReady True is Ready", []metav1.Condition{tenantReady, failingSvc}, degraded, 1, 1, false, ready},
		{"TenantReady Deleting is Deleting, over a failure", []metav1.Condition{deleting, nsTrue, failingSvc}, ready, 1, 2, false, tlmv1alpha1.TenantPhaseDeleting},
		{"TenantReady DeletionBlocked is Deleting", []metav1.Condition{blocked, nsFalse}, tlmv1alpha1.TenantPhaseDeleting, 2, 2, false, tlmv1alpha1.TenantPhaseDeleting},
		{"failure reason is Degraded", []metav1.Condition{tenantNotReady, nsTrue, failingSvc}, "", 0, 1, false, degraded},
		{"failure wins over Pending", []metav1.Condition{tenantNotReady, nsFalse, failingSvc}, "", 0, 1, false, degraded},
		{"failure on a new generation still Degraded", []metav1.Condition{tenantNotReady, nsTrue, failingSvc}, ready, 1, 2, false, degraded},
		{"AdminProvisioned failure ignored", []metav1.Condition{tenantNotReady, nsTrue, failedAdmin}, "", 0, 1, false, provisioning},
		{"TenantReady reason ignored", []metav1.Condition{failedTenantReady, nsTrue}, "", 0, 1, false, provisioning},
		{"failure reason with Unknown status ignored", []metav1.Condition{tenantNotReady, nsTrue, unknownFailure}, "", 0, 1, false, provisioning},
		{"prev Ready, same generation is Degraded", []metav1.Condition{tenantNotReady, nsTrue, waitingSvc}, ready, 3, 3, false, degraded},
		{"prev Degraded, same generation stays Degraded", []metav1.Condition{tenantNotReady, nsTrue, waitingSvc}, degraded, 3, 3, false, degraded},
		{"prev Ready, same generation, namespace not ready is Degraded", []metav1.Condition{tenantNotReady, nsFalse}, ready, 3, 3, false, degraded},
		{"prev Ready, new generation is Provisioning", []metav1.Condition{tenantNotReady, nsTrue, waitingSvc}, ready, 3, 4, false, provisioning},
		{"prev Degraded, new generation is Provisioning", []metav1.Condition{tenantNotReady, nsTrue, waitingSvc}, degraded, 3, 4, false, provisioning},
		{"prev Provisioning, same generation is Provisioning", []metav1.Condition{tenantNotReady, nsTrue, waitingSvc}, provisioning, 3, 3, false, provisioning},
		{"NamespaceReady False is Pending", []metav1.Condition{tenantNotReady, nsFalse, waitingSvc}, "", 0, 1, false, pending},
		{"NamespaceReady missing after provisioning is Provisioning", []metav1.Condition{tenantNotReady}, provisioning, 1, 1, false, provisioning},
		{"NamespaceReady missing while Pending stays Pending", []metav1.Condition{tenantNotReady}, pending, 1, 1, false, pending},
		{"prev Ready, new generation, namespace not ready is Provisioning", []metav1.Condition{tenantNotReady, nsFalse}, ready, 1, 2, false, provisioning},
		{"no conditions is Pending", nil, "", 0, 1, false, pending},
		{"prev Ready, same generation, our change to the namespace is Provisioning", []metav1.Condition{tenantNotReady, nsFalse}, ready, 3, 3, true, provisioning},
		{"prev Degraded, same generation, our change is Provisioning", []metav1.Condition{tenantNotReady, nsTrue, waitingSvc}, degraded, 3, 3, true, provisioning},
		{"our change does not hide a failure", []metav1.Condition{tenantNotReady, nsTrue, failingSvc}, ready, 3, 3, true, degraded},
		{"namespace ready, waiting is Provisioning", []metav1.Condition{tenantNotReady, nsTrue, waitingSvc}, pending, 1, 1, false, provisioning},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			NewWithT(t).Expect(Phase(tt.conds, tt.prevPhase, tt.prevGen, tt.gen, tt.changed)).To(Equal(tt.want))
		})
	}
}
