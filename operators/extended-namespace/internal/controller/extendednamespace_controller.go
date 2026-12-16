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

// Package controller reconciles ExtendedNamespaces into tenant namespaces.
package controller

import (
	"context"
	"errors"
	"fmt"
	"slices"
	"strings"

	corev1 "k8s.io/api/core/v1"
	networkingv1 "k8s.io/api/networking/v1"
	rbacv1 "k8s.io/api/rbac/v1"
	"k8s.io/apimachinery/pkg/api/equality"
	apierrors "k8s.io/apimachinery/pkg/api/errors"
	"k8s.io/apimachinery/pkg/api/meta"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/apis/meta/v1/unstructured"
	"k8s.io/apimachinery/pkg/runtime"
	"k8s.io/apimachinery/pkg/types"
	ctrl "sigs.k8s.io/controller-runtime"
	"sigs.k8s.io/controller-runtime/pkg/client"
	logf "sigs.k8s.io/controller-runtime/pkg/log"

	tlmv1alpha1 "github.com/thequantaspace/tlm-platform/api/v1alpha1"
)

// Reconciler reconciles an ExtendedNamespace into tenant-<tenantName> and its prerequisites.
type Reconciler struct {
	client.Client
	// APIReader reads the Namespace live, so the check right after an apply sees the new object.
	APIReader client.Reader
	Options   Options
}

// +kubebuilder:rbac:groups=tlm.quantaspace.com,resources=extendednamespaces,verbs=get;list;watch
// +kubebuilder:rbac:groups=tlm.quantaspace.com,resources=extendednamespaces/status,verbs=get;update;patch
// +kubebuilder:rbac:groups=tlm.quantaspace.com,resources=extendednamespaces/finalizers,verbs=update
// +kubebuilder:rbac:groups="",resources=namespaces;services;resourcequotas;limitranges,verbs=get;list;watch;create;patch
// +kubebuilder:rbac:groups="",resources=serviceaccounts,verbs=get;list;watch;create;patch;delete
// +kubebuilder:rbac:groups=rbac.authorization.k8s.io,resources=roles;rolebindings,verbs=get;list;watch;create;patch;delete
// +kubebuilder:rbac:groups=networking.k8s.io,resources=networkpolicies,verbs=get;list;watch;create;patch;delete
// +kubebuilder:rbac:groups=rbac.authorization.k8s.io,resources=clusterroles,verbs=bind,resourceNames=tlm-tenant-operator-tenant-secrets
// +kubebuilder:rbac:groups=discovery.k8s.io,resources=endpointslices,verbs=get;list;watch,namespace=default
// +kubebuilder:rbac:groups=cert-manager.io,resources=certificates,verbs=get;list;watch;create;patch;delete

// Reconcile drives the cluster toward the state described by one ExtendedNamespace.
func (r *Reconciler) Reconcile(ctx context.Context, req ctrl.Request) (ctrl.Result, error) {
	en := &tlmv1alpha1.ExtendedNamespace{}
	if err := r.Get(ctx, req.NamespacedName, en); err != nil {
		return ctrl.Result{}, client.IgnoreNotFound(err)
	}
	if !en.DeletionTimestamp.IsZero() {
		return ctrl.Result{}, r.reportTermination(ctx, en)
	}

	cond, err := r.converge(ctx, en)
	if err != nil {
		reason := tlmv1alpha1.ExtendedNamespaceReasonApplyFailed
		if errors.Is(err, errNoAPIServerEndpoints) {
			reason = reasonAPIServerEndpointsUnavailable
		}
		cond = notReady(en.Generation, reason, err.Error())
		if statusErr := r.writeStatus(ctx, en, cond); statusErr != nil {
			logf.FromContext(ctx).Error(statusErr, "writing ApplyFailed status")
		}
		return ctrl.Result{}, err
	}
	if err := r.writeStatus(ctx, en, cond); err != nil {
		return ctrl.Result{}, err
	}
	logf.FromContext(ctx).V(1).Info("reconciled", "ready", cond.Status, "reason", cond.Reason)
	return ctrl.Result{}, nil
}

// converge applies the desired state and returns the Ready condition it observes.
func (r *Reconciler) converge(ctx context.Context, en *tlmv1alpha1.ExtendedNamespace) (metav1.Condition, error) {
	en, reserved := withoutReservedServices(en)
	cond, err := r.convergeServices(ctx, en)
	if err != nil || len(reserved) == 0 || cond.Reason == tlmv1alpha1.ExtendedNamespaceReasonNamespaceConflict {
		return cond, err
	}
	// The rest of the namespace converges, and prune removes anything issued for the names
	// before, but Ready stays False until the spec drops them.
	return notReady(en.Generation, tlmv1alpha1.ExtendedNamespaceReasonReservedServiceName, fmt.Sprintf(
		"spec lists reserved service names %s; no ServiceAccount, Certificate or network access is issued for them",
		strings.Join(reserved, ", "))), nil
}

// withoutReservedServices returns en without the reserved service names, in every list that names
// services, and those names. A certificate for one would carry a TLM or platform identity. The
// ServiceBlueprint CRD and webhook already deny such blueprints; this catches an ExtendedNamespace
// written another way.
func withoutReservedServices(en *tlmv1alpha1.ExtendedNamespace) (*tlmv1alpha1.ExtendedNamespace, []string) {
	// Every list is checked on its own: a name only in mailEgress or operatorAccess would still
	// open a NetworkPolicy to pods with that label.
	names := slices.Concat(en.Spec.Services, en.Spec.MailEgress)
	for _, a := range en.Spec.OperatorAccess {
		names = append(names, a.Service)
	}
	var reserved []string
	for _, s := range names {
		if tlmv1alpha1.IsReservedServiceName(s) && !slices.Contains(reserved, s) {
			reserved = append(reserved, s)
		}
	}
	if len(reserved) == 0 {
		return en, nil
	}
	out := en.DeepCopy()
	out.Spec.Services = slices.DeleteFunc(out.Spec.Services, tlmv1alpha1.IsReservedServiceName)
	out.Spec.MailEgress = slices.DeleteFunc(out.Spec.MailEgress, tlmv1alpha1.IsReservedServiceName)
	out.Spec.OperatorAccess = slices.DeleteFunc(out.Spec.OperatorAccess, func(a tlmv1alpha1.ServicePorts) bool {
		return tlmv1alpha1.IsReservedServiceName(a.Service)
	})
	return out, reserved
}

func (r *Reconciler) convergeServices(ctx context.Context, en *tlmv1alpha1.ExtendedNamespace) (metav1.Condition, error) {
	nsName := tenantNamespace(en.Spec.TenantName)

	existing := &corev1.Namespace{}
	switch err := r.APIReader.Get(ctx, types.NamespacedName{Name: nsName}, existing); {
	case err == nil:
		if !metav1.IsControlledBy(existing, en) {
			return notReady(en.Generation, tlmv1alpha1.ExtendedNamespaceReasonNamespaceConflict,
				fmt.Sprintf("namespace %s exists and is not controlled by this ExtendedNamespace", nsName)), nil
		}
	case !apierrors.IsNotFound(err):
		return metav1.Condition{}, err
	}

	api, err := r.apiServerEndpointsNow(ctx)
	if err != nil {
		return metav1.Condition{}, err
	}
	desired, err := desiredState(en, api, r.Options)
	if err != nil {
		return metav1.Condition{}, err
	}
	if err := r.apply(ctx, desired[:1]); err != nil {
		return metav1.Condition{}, err
	}

	ns := &corev1.Namespace{}
	if err := r.APIReader.Get(ctx, types.NamespacedName{Name: nsName}, ns); err != nil {
		return metav1.Condition{}, err
	}
	if ns.Status.Phase != corev1.NamespaceActive {
		return readyCondition(en.Generation, ns.Status.Phase, en.Spec.Services, nil), nil
	}

	if err := r.apply(ctx, desired[1:]); err != nil {
		return metav1.Condition{}, err
	}
	if err := r.prune(ctx, en); err != nil {
		return metav1.Condition{}, err
	}

	certs := certificateList()
	if err := r.List(ctx, certs, client.InNamespace(nsName)); err != nil {
		return metav1.Condition{}, err
	}
	return readyCondition(en.Generation, ns.Status.Phase, en.Spec.Services, certs.Items), nil
}

func (r *Reconciler) apply(ctx context.Context, objs []runtime.ApplyConfiguration) error {
	for _, ac := range objs {
		if err := r.Apply(ctx, ac, client.FieldOwner(fieldOwner), client.ForceOwnership); err != nil {
			return fmt.Errorf("applying desired state: %w", err)
		}
	}
	return nil
}

// reportTermination writes Ready=False, reason Terminating, on a deleting ExtendedNamespace, with what
// the namespace's own deletion waits for. It applies and prunes nothing: the foreground delete and
// the namespace controller remove everything.
func (r *Reconciler) reportTermination(ctx context.Context, en *tlmv1alpha1.ExtendedNamespace) error {
	nsName := tenantNamespace(en.Spec.TenantName)
	ns := &corev1.Namespace{}
	switch err := r.APIReader.Get(ctx, types.NamespacedName{Name: nsName}, ns); {
	case apierrors.IsNotFound(err):
		ns = nil
	case err != nil:
		return err
	}
	cond := terminatingCondition(en.Generation, nsName, ns, ns != nil && metav1.IsControlledBy(ns, en))
	// The garbage collector removes the ExtendedNamespace once the namespace is gone, often before
	// this write lands; there is nothing left to report on then.
	return client.IgnoreNotFound(r.writeStatus(ctx, en, cond))
}

// writeStatus patches the status only when it differs from the stored one.
func (r *Reconciler) writeStatus(ctx context.Context, en *tlmv1alpha1.ExtendedNamespace, cond metav1.Condition) error {
	old := en.DeepCopy()
	en.Status.ObservedGeneration = en.Generation
	meta.SetStatusCondition(&en.Status.Conditions, cond)
	if equality.Semantic.DeepEqual(old.Status, en.Status) {
		return nil
	}
	if err := r.Status().Patch(ctx, en, client.MergeFrom(old)); err != nil {
		return err
	}
	if prev := meta.FindStatusCondition(old.Status.Conditions, cond.Type); prev == nil ||
		prev.Status != cond.Status || prev.Reason != cond.Reason || prev.Message != cond.Message {
		logf.FromContext(ctx).Info("ready condition changed", "status", cond.Status, "reason", cond.Reason, "message", cond.Message)
	}
	return nil
}

// SetupWithManager registers the reconciler and the watches on everything it owns.
func (r *Reconciler) SetupWithManager(mgr ctrl.Manager) error {
	cert := &unstructured.Unstructured{}
	cert.SetGroupVersionKind(certificateGVK)

	b := ctrl.NewControllerManagedBy(mgr).
		For(&tlmv1alpha1.ExtendedNamespace{}).
		Owns(&corev1.Namespace{}).
		Owns(&corev1.ServiceAccount{}).
		Owns(&corev1.Service{}).
		Owns(&corev1.ResourceQuota{}).
		Owns(&corev1.LimitRange{}).
		Owns(&rbacv1.Role{}).
		Owns(&rbacv1.RoleBinding{}).
		Owns(&networkingv1.NetworkPolicy{}).
		Owns(cert)
	return r.watchAPIServerSlice(b).
		Named("extendednamespace").
		Complete(r)
}
