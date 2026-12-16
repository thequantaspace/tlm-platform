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

	"github.com/go-logr/logr"
	"k8s.io/apimachinery/pkg/api/meta"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/types"
	"k8s.io/client-go/util/workqueue"
	ctrl "sigs.k8s.io/controller-runtime"
	"sigs.k8s.io/controller-runtime/pkg/builder"
	"sigs.k8s.io/controller-runtime/pkg/client"
	"sigs.k8s.io/controller-runtime/pkg/controller"
	"sigs.k8s.io/controller-runtime/pkg/event"
	"sigs.k8s.io/controller-runtime/pkg/handler"
	"sigs.k8s.io/controller-runtime/pkg/predicate"
	"sigs.k8s.io/controller-runtime/pkg/reconcile"

	tlmv1alpha1 "github.com/thequantaspace/tlm-platform/api/v1alpha1"
)

// ControllerName is the onboarding controller's name, in logs and controller-runtime metrics.
const ControllerName = "tenant-onboarding"

const maxConcurrentReconciles = 4

// Backoff of a failed pass: from 2s, doubling, up to 5 minutes.
const (
	backoffBase = 2 * time.Second
	backoffMax  = 5 * time.Minute
)

// SetupWithManager registers the controller with its own workqueue, so slow app endpoints never
// hold up the provisioning reconciler.
func (r *Reconciler) SetupWithManager(mgr ctrl.Manager) error {
	return ctrl.NewControllerManagedBy(mgr).
		For(&tlmv1alpha1.Tenant{}, builder.WithPredicates(onboardingRelevant)).
		Watches(&tlmv1alpha1.ServiceBlueprint{}, handler.EnqueueRequestsFromMapFunc(r.allTenants)).
		Named(ControllerName).
		WithOptions(controller.Options{
			MaxConcurrentReconciles: maxConcurrentReconciles,
			RateLimiter:             workqueue.NewTypedItemExponentialFailureRateLimiter[reconcile.Request](backoffBase, backoffMax),
			LogConstructor:          logConstructor(mgr.GetLogger()),
		}).
		Complete(r)
}

// onboardingRelevant admits creates, deletes (Reconcile then drops the Tenant's metric series), and updates that change the generation (the AdminProvisioned
// condition then reports the new one), TenantReady's status, the resend annotation or an onboarding
// flag. Label and other metadata changes don't concern the bootstrap.
var onboardingRelevant = predicate.Funcs{
	CreateFunc:  func(event.CreateEvent) bool { return true },
	DeleteFunc:  func(event.DeleteEvent) bool { return true },
	GenericFunc: func(event.GenericEvent) bool { return true },
	UpdateFunc: func(e event.UpdateEvent) bool {
		oldT, ok1 := e.ObjectOld.(*tlmv1alpha1.Tenant)
		newT, ok2 := e.ObjectNew.(*tlmv1alpha1.Tenant)
		if !ok1 || !ok2 {
			return false
		}
		return oldT.Generation != newT.Generation || tenantReady(oldT) != tenantReady(newT) ||
			oldT.Annotations[tlmv1alpha1.AnnotationResendInvite] != newT.Annotations[tlmv1alpha1.AnnotationResendInvite] ||
			!sameOnboarding(oldT, newT)
	},
}

func tenantReady(t *tlmv1alpha1.Tenant) metav1.ConditionStatus {
	if c := meta.FindStatusCondition(t.Status.Conditions, tlmv1alpha1.TenantConditionTenantReady); c != nil {
		return c.Status
	}
	return metav1.ConditionUnknown
}

// sameOnboarding compares the onboarding flags. It leaves out the AdminProvisioned condition: only a
// failed step changes the condition alone, and its retry must wait for the backoff.
func sameOnboarding(a, b *tlmv1alpha1.Tenant) bool {
	sa, sb := a.Status, b.Status
	return sa.AdminProvisioned == sb.AdminProvisioned && sa.InvitationSent == sb.InvitationSent &&
		sa.AdminActivated == sb.AdminActivated && sa.InviteResendHandled == sb.InviteResendHandled
}

// allTenants enqueues every Tenant: a blueprint change can add, move or remove a hook.
func (r *Reconciler) allTenants(ctx context.Context, _ client.Object) []reconcile.Request {
	list := &tlmv1alpha1.TenantList{}
	if err := r.Client.List(ctx, list); err != nil {
		ctrl.LoggerFrom(ctx).Error(err, "listing Tenants for a blueprint event")
		return nil
	}
	reqs := make([]reconcile.Request, 0, len(list.Items))
	for i := range list.Items {
		reqs = append(reqs, reconcile.Request{NamespacedName: types.NamespacedName{Name: list.Items[i].Name}})
	}
	return reqs
}

// logConstructor gives every log line of a pass tenant=<name>, as the main controller does.
func logConstructor(base logr.Logger) func(*reconcile.Request) logr.Logger {
	log := base.WithValues("controller", ControllerName,
		"controllerGroup", tlmv1alpha1.GroupVersion.Group, "controllerKind", "Tenant")
	return func(req *reconcile.Request) logr.Logger {
		if req == nil {
			return log
		}
		return log.WithValues("Tenant", map[string]string{"name": req.Name},
			"namespace", req.Namespace, "name", req.Name, "tenant", req.Name)
	}
}
