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
	"k8s.io/apimachinery/pkg/api/meta"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"

	tlmv1alpha1 "github.com/thequantaspace/tlm-platform/api/v1alpha1"
)

// Phase derives status.phase. Deleting while TenantReady carries a deletion reason, which only the
// finalizer writes, once the deletionTimestamp is set; Ready exactly when TenantReady is True;
// Degraded on a failure, or when a Ready or Degraded tenant loses readiness at the same generation
// while some not-ready input is not in progress (rolloutInProgress, see RolloutInProgress); Pending
// until the namespace is first ready; Provisioning otherwise.
func Phase(conds []metav1.Condition, prevPhase tlmv1alpha1.TenantPhase, prevObservedGen, gen int64, rolloutInProgress bool) tlmv1alpha1.TenantPhase {
	ready := meta.FindStatusCondition(conds, tlmv1alpha1.TenantConditionTenantReady)
	if ready != nil && IsDeletion(ready.Reason) {
		return tlmv1alpha1.TenantPhaseDeleting
	}
	if ready != nil && ready.Status == metav1.ConditionTrue {
		return tlmv1alpha1.TenantPhaseReady
	}
	for _, c := range conds {
		if c.Type != tlmv1alpha1.TenantConditionTenantReady && c.Type != tlmv1alpha1.TenantConditionAdminProvisioned &&
			c.Status == metav1.ConditionFalse && IsFailure(c.Reason) {
			return tlmv1alpha1.TenantPhaseDegraded
		}
	}
	if (prevPhase == tlmv1alpha1.TenantPhaseReady || prevPhase == tlmv1alpha1.TenantPhaseDegraded) && prevObservedGen == gen && !rolloutInProgress {
		return tlmv1alpha1.TenantPhaseDegraded
	}
	firstProvisioning := prevPhase == "" || prevPhase == tlmv1alpha1.TenantPhasePending
	if firstProvisioning && !meta.IsStatusConditionTrue(conds, tlmv1alpha1.TenantConditionNamespaceReady) {
		return tlmv1alpha1.TenantPhasePending
	}
	return tlmv1alpha1.TenantPhaseProvisioning
}
