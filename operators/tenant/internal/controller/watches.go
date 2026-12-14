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
	"sync"

	"github.com/go-logr/logr"
	appsv1 "k8s.io/api/apps/v1"
	corev1 "k8s.io/api/core/v1"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/apis/meta/v1/unstructured"
	"k8s.io/apimachinery/pkg/runtime/schema"
	"k8s.io/apimachinery/pkg/types"
	toolscache "k8s.io/client-go/tools/cache"
	ctrl "sigs.k8s.io/controller-runtime"
	"sigs.k8s.io/controller-runtime/pkg/builder"
	"sigs.k8s.io/controller-runtime/pkg/cache"
	"sigs.k8s.io/controller-runtime/pkg/client"
	"sigs.k8s.io/controller-runtime/pkg/controller"
	"sigs.k8s.io/controller-runtime/pkg/event"
	"sigs.k8s.io/controller-runtime/pkg/handler"
	"sigs.k8s.io/controller-runtime/pkg/predicate"
	"sigs.k8s.io/controller-runtime/pkg/reconcile"
	"sigs.k8s.io/controller-runtime/pkg/source"

	tlmv1alpha1 "github.com/thequantaspace/tlm-platform/api/v1alpha1"
	"github.com/thequantaspace/tlm-platform/operators/tenant/internal/admission"
	"github.com/thequantaspace/tlm-platform/operators/tenant/internal/ingress"
)

// watchRole says how a watched kind maps to Tenants; one kind can need both.
type watchRole string

const (
	roleChild     watchRole = "child"
	roleNamespace watchRole = "namespace"
)

type watchKey struct {
	gvk  schema.GroupVersionKind
	role watchRole
}

// watchSet starts one watch per kind and role the catalog or a release names, once. Watches are
// never removed: a deleted blueprint's informer lives until the operator restarts.
type watchSet struct {
	mu      sync.Mutex
	started map[watchKey]bool
	ctrl    controller.Controller
	cache   cache.Cache
}

// Ensure starts a watch on gvk for role, with h, unless one is running.
func (w *watchSet) Ensure(gvk schema.GroupVersionKind, role watchRole, h handler.EventHandler) error {
	w.mu.Lock()
	defer w.mu.Unlock()
	key := watchKey{gvk, role}
	if w.started[key] {
		return nil
	}
	u := &unstructured.Unstructured{}
	u.SetGroupVersionKind(gvk)
	if err := w.ctrl.Watch(source.Kind[client.Object](w.cache, u, h)); err != nil {
		return fmt.Errorf("watching %s: %w", gvk, err)
	}
	w.started[key] = true
	return nil
}

// watching reports whether gvk has an informer, for any role.
func (w *watchSet) watching(gvk schema.GroupVersionKind) bool {
	w.mu.Lock()
	defer w.mu.Unlock()
	return w.started[watchKey{gvk, roleChild}] || w.started[watchKey{gvk, roleNamespace}]
}

// ownerHandler enqueues the Tenant that controls a child CR.
func (r *Reconciler) ownerHandler() handler.EventHandler {
	return handler.EnqueueRequestForOwner(r.Scheme, r.Mapper, &tlmv1alpha1.Tenant{}, handler.OnlyControllerOwner())
}

// namespaceHandler enqueues Tenant <t> for an object in tenant-<t>.
func (r *Reconciler) namespaceHandler() handler.EventHandler {
	return handler.EnqueueRequestsFromMapFunc(func(_ context.Context, o client.Object) []reconcile.Request {
		t, ok := tenantFromNamespace(o.GetNamespace())
		if !ok {
			return nil
		}
		return []reconcile.Request{{NamespacedName: types.NamespacedName{Name: t}}}
	})
}

// allTenants enqueues every Tenant; any blueprint event can change any Tenant's catalog.
func (r *Reconciler) allTenants(ctx context.Context, _ client.Object) []reconcile.Request {
	list := &tlmv1alpha1.TenantList{}
	if err := r.List(ctx, list); err != nil {
		ctrl.LoggerFrom(ctx).Error(err, "listing Tenants for a blueprint event")
		return nil
	}
	reqs := make([]reconcile.Request, 0, len(list.Items))
	for i := range list.Items {
		reqs = append(reqs, reconcile.Request{NamespacedName: types.NamespacedName{Name: list.Items[i].Name}})
	}
	return reqs
}

// sameSubdomain enqueues the other Tenants that claim o's subdomain. On a create, an earlier
// claimant re-checks who holds the host; on a delete, the next claimant takes it over.
func (r *Reconciler) sameSubdomain(ctx context.Context, o client.Object) []reconcile.Request {
	t, ok := o.(*tlmv1alpha1.Tenant)
	if !ok {
		return nil
	}
	list := &tlmv1alpha1.TenantList{}
	if err := r.List(ctx, list, client.MatchingFields{admission.SubdomainIndex: t.Spec.Subdomain}); err != nil {
		ctrl.LoggerFrom(ctx).Error(err, "listing Tenants with the same subdomain", "tenant", t.Name, "subdomain", t.Spec.Subdomain)
		return nil
	}
	var reqs []reconcile.Request
	for i := range list.Items {
		if name := list.Items[i].Name; name != t.Name {
			reqs = append(reqs, reconcile.Request{NamespacedName: types.NamespacedName{Name: name}})
		}
	}
	return reqs
}

// createOrDelete passes Tenant creates and deletes; an update can't change the subdomain.
var createOrDelete = predicate.Funcs{
	UpdateFunc:  func(event.UpdateEvent) bool { return false },
	GenericFunc: func(event.GenericEvent) bool { return false },
}

// tenantLogConstructor gives every log line of a reconcile, controller-runtime's own included (such
// as "Reconciler error"), the key tenant=<name>, next to the fields controller-runtime sets itself.
// Reconcile logs through this logger, so it adds no tenant key of its own.
func tenantLogConstructor(base logr.Logger) func(*reconcile.Request) logr.Logger {
	log := base.WithValues("controller", controllerName,
		"controllerGroup", tlmv1alpha1.GroupVersion.Group, "controllerKind", "Tenant")
	return func(req *reconcile.Request) logr.Logger {
		if req == nil {
			return log
		}
		// The Tenant is cluster-scoped, so its reference is the name alone, as controller-runtime logs it.
		return log.WithValues("Tenant", map[string]string{"name": req.Name},
			"namespace", req.Namespace, "name", req.Name, "tenant", req.Name)
	}
}

const controllerName = "tenant"

// maxConcurrentReconciles lets other Tenants proceed while one waits on a slow first cache read.
const maxConcurrentReconciles = 4

// SetupWithManager registers the controller and its static watches. Child kinds and readiness
// kinds get their watches during reconciles, as the catalog names them.
func (r *Reconciler) SetupWithManager(mgr ctrl.Manager) error {
	route := &unstructured.Unstructured{}
	route.SetGroupVersionKind(ingress.HTTPRouteGVK)
	policy := &unstructured.Unstructured{}
	policy.SetGroupVersionKind(ingress.BackendTLSPolicyGVK)

	c, err := ctrl.NewControllerManagedBy(mgr).
		For(&tlmv1alpha1.Tenant{}, builder.WithPredicates(predicate.Or(predicate.GenerationChangedPredicate{}, predicate.LabelChangedPredicate{}))).
		Owns(&tlmv1alpha1.ExtendedNamespace{}).
		Owns(route).
		Owns(policy).
		Watches(&tlmv1alpha1.ServiceBlueprint{}, handler.EnqueueRequestsFromMapFunc(r.allTenants)).
		Watches(&tlmv1alpha1.Tenant{}, handler.EnqueueRequestsFromMapFunc(r.sameSubdomain), builder.WithPredicates(createOrDelete)).
		Watches(&appsv1.Deployment{}, r.namespaceHandler()).
		Watches(&appsv1.StatefulSet{}, r.namespaceHandler()).
		Named(controllerName).
		WithOptions(controller.Options{
			MaxConcurrentReconciles: maxConcurrentReconciles,
			LogConstructor:          tenantLogConstructor(mgr.GetLogger()),
		}).
		Build(r)
	if err != nil {
		return err
	}
	r.watches = &watchSet{started: map[watchKey]bool{}, ctrl: c, cache: mgr.GetCache()}
	return nil
}

// CacheOptions keeps Deployments and StatefulSets small in the cache: the readiness check reads
// only their metadata, replica counts and revisions.
func CacheOptions() cache.Options {
	return cache.Options{
		DefaultTransform: cache.TransformStripManagedFields(),
		ByObject: map[client.Object]cache.ByObject{
			&appsv1.Deployment{}:  {Transform: stripWorkload},
			&appsv1.StatefulSet{}: {Transform: stripWorkload},
		},
	}
}

// ClientOptions makes the client read unstructured objects (child CRs, routes, policies) from the cache.
// Secrets are never cached: the operator may not list or watch them, and a cluster-wide informer of
// tenant credentials must not exist.
func ClientOptions() client.Options {
	return client.Options{Cache: &client.CacheOptions{Unstructured: true, DisableFor: []client.Object{&corev1.Secret{}}}}
}

var _ toolscache.TransformFunc = stripWorkload

func stripWorkload(in any) (any, error) {
	switch o := in.(type) {
	case *appsv1.Deployment:
		o.Spec.Template = corev1.PodTemplateSpec{}
		stripMeta(&o.ObjectMeta)
	case *appsv1.StatefulSet:
		o.Spec.Template = corev1.PodTemplateSpec{}
		o.Spec.VolumeClaimTemplates = nil
		stripMeta(&o.ObjectMeta)
	}
	return in, nil
}

func stripMeta(m *metav1.ObjectMeta) {
	m.ManagedFields = nil
	m.Annotations = nil
}
