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
	"fmt"
	"strings"
	"time"

	corev1 "k8s.io/api/core/v1"
	"k8s.io/apimachinery/pkg/api/equality"
	apierrors "k8s.io/apimachinery/pkg/api/errors"
	"k8s.io/apimachinery/pkg/api/meta"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/types"
	"k8s.io/client-go/util/retry"
	ctrl "sigs.k8s.io/controller-runtime"
	"sigs.k8s.io/controller-runtime/pkg/client"
	"sigs.k8s.io/controller-runtime/pkg/controller/controllerutil"
	logf "sigs.k8s.io/controller-runtime/pkg/log"

	tlmv1alpha1 "github.com/thequantaspace/tlm-platform/api/v1alpha1"
	"github.com/thequantaspace/tlm-platform/operators/tenant/internal/rollup"
)

// Tenant events of the deletion. Each is emitted on a persisted transition only, so a restart
// repeats none.
const (
	EventDeletionStarted   = "DeletionStarted"
	EventDeletionBlocked   = "DeletionBlocked"
	EventDeletionCompleted = "DeletionCompleted"
)

// DefaultDeletionBlockedAfter is how long a deletion may wait before TenantReady says DeletionBlocked.
const DefaultDeletionBlockedAfter = 10 * time.Minute

// deletionRequeue is the pause between checks while the namespace goes; the ExtendedNamespace's
// delete event usually wakes us earlier.
const deletionRequeue = 10 * time.Second

func (r *Reconciler) deletionBlockedAfter() time.Duration {
	if r.DeletionBlockedAfter <= 0 {
		return DefaultDeletionBlockedAfter
	}
	return r.DeletionBlockedAfter
}

// cleanup is what the finalizer found on one pass.
type cleanup struct {
	done bool
	// waitingFor completes "deleting: ..." in TenantReady.
	waitingFor string
	namespace  metav1.Condition
}

// finalize runs one pass of the cleanup: it deletes the ExtendedNamespace this Tenant controls,
// waits until it and tenant-<t> are gone, then removes our finalizer. It writes no ExtendedNamespace
// spec, child, route or Secret. Every step reads persisted state, so a new manager resumes it.
func (r *Reconciler) finalize(ctx context.Context, t *tlmv1alpha1.Tenant) (ctrl.Result, error) {
	c, err := r.observeCleanup(ctx, t)
	if err != nil {
		return ctrl.Result{}, err
	}
	if c.done {
		if others := otherFinalizers(t); len(others) > 0 {
			// The Tenant outlives our finalizer; say that our part is over, not what we no longer wait for.
			c.waitingFor = "cleanup complete; waiting for finalizers " + strings.Join(others, ", ")
			c.namespace = rollup.Condition(tlmv1alpha1.TenantConditionNamespaceReady, false, rollup.ReasonDeleting,
				"cleanup complete", t.Generation)
			if err := r.writeDeletingStatus(ctx, t, c); err != nil {
				return ctrl.Result{}, err
			}
		}
		return ctrl.Result{}, r.completeCleanup(ctx, t)
	}
	if err := r.writeDeletingStatus(ctx, t, c); err != nil {
		return ctrl.Result{}, err
	}
	// We come back at the DeletionBlocked deadline if that is sooner.
	after := deletionRequeue
	if untilBlocked := time.Until(t.DeletionTimestamp.Add(r.deletionBlockedAfter())); untilBlocked > 0 && untilBlocked < after {
		after = untilBlocked + time.Second
	}
	return ctrl.Result{RequeueAfter: after}, nil
}

// observeCleanup reads the ExtendedNamespace, deletes it when it's ours and not yet deleting, and
// falls back to the Namespace once it's gone.
func (r *Reconciler) observeCleanup(ctx context.Context, t *tlmv1alpha1.Tenant) (cleanup, error) {
	en := &tlmv1alpha1.ExtendedNamespace{}
	switch err := r.APIReader.Get(ctx, types.NamespacedName{Name: t.Name}, en); {
	case apierrors.IsNotFound(err):
		return r.observeNamespace(ctx, t)
	case err != nil:
		return cleanup{}, fmt.Errorf("reading ExtendedNamespace %s: %w", t.Name, err)
	}
	if !metav1.IsControlledBy(en, t) {
		// A conflicting or orphaned ExtendedNamespace isn't ours to remove.
		return cleanup{done: true}, nil
	}
	if controllerutil.ContainsFinalizer(t, metav1.FinalizerOrphanDependents) {
		// kubectl delete --cascade=orphan: the garbage collector removes our owner reference from the
		// ExtendedNamespace, and then the orphan finalizer. Until then it is still controlled by us,
		// but the user asked to keep it, so we delete nothing and wait.
		return cleanup{
			waitingFor: "waiting for the garbage collector to orphan ExtendedNamespace " + t.Name,
			namespace: rollup.Condition(tlmv1alpha1.TenantConditionNamespaceReady, false, rollup.ReasonDeleting,
				fmt.Sprintf("ExtendedNamespace %s: kept, as the deletion orphans dependents", t.Name), t.Generation),
		}, nil
	}
	if en.DeletionTimestamp.IsZero() {
		uid := en.UID
		err := r.Delete(ctx, en, client.PropagationPolicy(metav1.DeletePropagationForeground),
			client.Preconditions{UID: &uid})
		switch {
		case apierrors.IsNotFound(err), apierrors.IsConflict(err):
			// Gone, or replaced by another object of the name: the next pass reads what is there.
		case err != nil:
			return cleanup{}, fmt.Errorf("deleting ExtendedNamespace %s: %w", t.Name, err)
		default:
			logf.FromContext(ctx).Info("deleting ExtendedNamespace", "propagation", metav1.DeletePropagationForeground)
		}
	}
	ns := rollup.NamespaceCondition(t.Name, en, t.Generation)
	if ns.Reason != rollup.ReasonDeleting {
		// The extended namespace operator hasn't reported Terminating yet.
		ns = rollup.Condition(tlmv1alpha1.TenantConditionNamespaceReady, false, rollup.ReasonDeleting,
			fmt.Sprintf("ExtendedNamespace %s: deletion requested", t.Name), t.Generation)
	}
	return cleanup{waitingFor: "waiting for " + ns.Message, namespace: ns}, nil
}

// observeNamespace waits for tenant-<t> while it still belongs to an ExtendedNamespace named <t>;
// this covers an ExtendedNamespace someone else deleted in the background.
func (r *Reconciler) observeNamespace(ctx context.Context, t *tlmv1alpha1.Tenant) (cleanup, error) {
	name := tenantNamespace(t.Name)
	ns := &corev1.Namespace{}
	switch err := r.APIReader.Get(ctx, types.NamespacedName{Name: name}, ns); {
	case apierrors.IsNotFound(err):
		return cleanup{done: true}, nil
	case err != nil:
		return cleanup{}, fmt.Errorf("reading namespace %s: %w", name, err)
	}
	if !ownedByExtendedNamespace(ns, t.Name) {
		return cleanup{done: true}, nil
	}
	msg, waiting := fmt.Sprintf("namespace %s is terminating", name), "to be removed"
	if ns.DeletionTimestamp.IsZero() {
		msg, waiting = fmt.Sprintf("namespace %s is not deleted yet", name), "to be deleted"
	}
	return cleanup{
		waitingFor: fmt.Sprintf("waiting for namespace %s %s", name, waiting),
		namespace:  rollup.Condition(tlmv1alpha1.TenantConditionNamespaceReady, false, rollup.ReasonDeleting, msg, t.Generation),
	}, nil
}

// otherFinalizers are the Tenant's finalizers besides ours.
func otherFinalizers(t *tlmv1alpha1.Tenant) []string {
	var others []string
	for _, f := range t.Finalizers {
		if f != tlmv1alpha1.TenantFinalizer {
			others = append(others, f)
		}
	}
	return others
}

func ownedByExtendedNamespace(ns *corev1.Namespace, name string) bool {
	for _, ref := range ns.OwnerReferences {
		if ref.Kind == "ExtendedNamespace" && ref.Name == name && ref.APIVersion == tlmv1alpha1.GroupVersion.String() {
			return true
		}
	}
	return false
}

// writeDeletingStatus writes phase Deleting and the reason, only on change, and emits an event for a
// transition it persisted.
func (r *Reconciler) writeDeletingStatus(ctx context.Context, t *tlmv1alpha1.Tenant, c cleanup) error {
	reason := rollup.ReasonDeleting
	if !c.done && time.Since(t.DeletionTimestamp.Time) > r.deletionBlockedAfter() {
		reason = rollup.ReasonDeletionBlocked
	}
	old := t.DeepCopy()
	rollup.ApplyDeleting(&t.Status, c.namespace, reason, "deleting: "+c.waitingFor, t.Generation)
	if equality.Semantic.DeepEqual(old.Status, t.Status) {
		return nil
	}
	if err := r.Status().Patch(ctx, t, client.MergeFromWithOptions(old, client.MergeFromWithOptimisticLock{}), client.FieldOwner(FieldOwner)); err != nil {
		return fmt.Errorf("writing Tenant status: %w", err)
	}
	logf.FromContext(ctx).Info("status changed", "phase", t.Status.Phase, "ready", metav1.ConditionFalse, "reason", reason, "message", "deleting: "+c.waitingFor)
	if old.Status.Phase != tlmv1alpha1.TenantPhaseDeleting {
		r.eventOf(t, corev1.EventTypeNormal, EventDeletionStarted, "Delete", "deleting the ExtendedNamespace and namespace "+tenantNamespace(t.Name))
	}
	if prev := meta.FindStatusCondition(old.Status.Conditions, tlmv1alpha1.TenantConditionTenantReady); reason == rollup.ReasonDeletionBlocked &&
		(prev == nil || prev.Reason != rollup.ReasonDeletionBlocked) {
		r.eventOf(t, corev1.EventTypeWarning, EventDeletionBlocked, "Delete",
			fmt.Sprintf("deletion has waited longer than %s: %s", r.deletionBlockedAfter(), c.waitingFor))
	}
	return nil
}

// completeCleanup removes our finalizer and records the deletion's duration.
func (r *Reconciler) completeCleanup(ctx context.Context, t *tlmv1alpha1.Tenant) error {
	removed, err := r.setFinalizer(ctx, t, false)
	if err != nil || !removed {
		return err
	}
	took := time.Since(t.DeletionTimestamp.Time)
	deletionDuration.Observe(took.Seconds())
	r.eventOf(t, corev1.EventTypeNormal, EventDeletionCompleted, "Delete", "the ExtendedNamespace and namespace "+tenantNamespace(t.Name)+" are gone")
	logf.FromContext(ctx).Info("tenant cleanup finished", "duration", took.Round(time.Millisecond).String())
	return nil
}

// setFinalizer adds (want) or removes our finalizer with a merge patch under an optimistic lock, so
// every other finalizer is kept. On a conflict it re-reads the Tenant live and retries. It reports
// whether its own patch changed the Tenant; a Tenant that is gone, or already as wanted, is no error.
// t is updated in place. We never add the finalizer to a Tenant that is being deleted, and never
// touch a re-created Tenant of the same name.
func (r *Reconciler) setFinalizer(ctx context.Context, t *tlmv1alpha1.Tenant, want bool) (bool, error) {
	changed, reread, uid := false, false, t.UID
	err := retry.RetryOnConflict(retry.DefaultRetry, func() error {
		if reread {
			if err := r.APIReader.Get(ctx, client.ObjectKeyFromObject(t), t); err != nil {
				return err
			}
			if t.UID != uid {
				// A new Tenant of the same name: its own reconcile handles it.
				return nil
			}
		}
		reread = true
		if controllerutil.ContainsFinalizer(t, tlmv1alpha1.TenantFinalizer) == want || (want && !t.DeletionTimestamp.IsZero()) {
			return nil
		}
		old := t.DeepCopy()
		if want {
			controllerutil.AddFinalizer(t, tlmv1alpha1.TenantFinalizer)
		} else {
			controllerutil.RemoveFinalizer(t, tlmv1alpha1.TenantFinalizer)
		}
		if err := r.Patch(ctx, t, client.MergeFromWithOptions(old, client.MergeFromWithOptimisticLock{}), client.FieldOwner(FieldOwner)); err != nil {
			return err
		}
		changed = true
		return nil
	})
	if apierrors.IsNotFound(err) {
		return false, nil
	}
	if err != nil {
		verb := "adding"
		if !want {
			verb = "removing"
		}
		return false, fmt.Errorf("%s finalizer %s: %w", verb, tlmv1alpha1.TenantFinalizer, err)
	}
	return changed, nil
}
