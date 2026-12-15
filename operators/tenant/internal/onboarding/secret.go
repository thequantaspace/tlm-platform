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
	"crypto/sha256"
	"encoding/hex"
	"fmt"
	"net/url"

	corev1 "k8s.io/api/core/v1"
	"k8s.io/apimachinery/pkg/api/equality"
	apierrors "k8s.io/apimachinery/pkg/api/errors"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/types"
	"k8s.io/client-go/util/retry"
	"sigs.k8s.io/controller-runtime/pkg/client"
	logf "sigs.k8s.io/controller-runtime/pkg/log"

	tlmv1alpha1 "github.com/thequantaspace/tlm-platform/api/v1alpha1"
)

const (
	// InviteSecretName holds the setup token from the provision response until the invitation is
	// recorded, and the hand-delivery link when no blueprint sends invitations.
	InviteSecretName = "tlm-admin-invite"

	secretKeyToken     = "token"
	secretKeySetupURL  = "setupURL"
	secretKeyExpiresAt = "expiresAt"
	// The admin as provisionAdmin received them: the invitation goes to these, never to spec.admin,
	// which can still change until status.adminProvisioned is recorded.
	secretKeyEmail     = "email"
	secretKeyFirstName = "firstName"
	secretKeyLastName  = "lastName"

	// FieldOwner is the field manager of every onboarding write, so managedFields show that this
	// controller owns the AdminProvisioned condition and the onboarding fields.
	FieldOwner = "tlm-tenant-onboarding"
	// managedBy is the operator, as on every object the tenant operator creates.
	managedBy      = "tlm-tenant-operator"
	labelManagedBy = "app.kubernetes.io/managed-by"
	labelTenant    = "tlm.quantaspace.com/tenant"

	// maxResendValue is the longest annotation value status.inviteResendHandled stores as it is.
	maxResendValue = 253
)

// ProvisionKey is the provisionAdmin idempotency key, and the adminStatus query key.
func ProvisionKey(uid types.UID) string { return "tlm-admin-" + string(uid) }

// InviteKey is the inviteAdmin idempotency key: the same token always gives the same key.
func InviteKey(uid types.UID, token string) string {
	sum := sha256.Sum256([]byte(token))
	return "tlm-invite-" + string(uid) + "-" + hex.EncodeToString(sum[:])[:16]
}

// SetupLink is https://<host><setupPath>?token=<token>.
func SetupLink(host, setupPath, token string) string {
	u := url.URL{Scheme: schemeHTTPS, Host: host, Path: setupPath, RawQuery: "token=" + url.QueryEscape(token)}
	return u.String()
}

// resendValue is what status.inviteResendHandled records for an annotation value: the value, or a
// digest of a value too long for the field.
func resendValue(v string) string {
	if len(v) <= maxResendValue {
		return v
	}
	sum := sha256.Sum256([]byte(v))
	return "sha256:" + hex.EncodeToString(sum[:])
}

// readInviteSecret reads the invite Secret live. A Secret of ours without a token or the admin's
// email counts as absent, so a reissue rewrites it.
func (r *Reconciler) readInviteSecret(ctx context.Context, t *tlmv1alpha1.Tenant) (*corev1.Secret, SecretState, error) {
	s := &corev1.Secret{}
	err := r.APIReader.Get(ctx, types.NamespacedName{Namespace: tenantNamespace(t.Name), Name: InviteSecretName}, s)
	switch {
	case apierrors.IsNotFound(err):
		return nil, SecretAbsent, nil
	case err != nil:
		return nil, SecretAbsent, fmt.Errorf("reading Secret %s/%s: %w", tenantNamespace(t.Name), InviteSecretName, err)
	case !metav1.IsControlledBy(s, t):
		return nil, SecretForeign, nil
	case len(s.Data[secretKeyToken]) == 0, len(s.Data[secretKeyEmail]) == 0:
		return s, SecretAbsent, nil
	}
	return s, SecretOurs, nil
}

// saveSecret stores the token, its link and the admin that req provisioned, before anything
// records them. It creates the Secret, or replaces the data of ours.
func (p *pass) saveSecret(ctx context.Context, req ProvisionRequest, resp ProvisionResponse) error {
	ns := tenantNamespace(p.t.Name)
	data := map[string][]byte{
		secretKeyToken:     []byte(resp.SetupToken),
		secretKeySetupURL:  []byte(SetupLink(p.host(), p.hooks.Provision.SetupPath, resp.SetupToken)),
		secretKeyExpiresAt: []byte(resp.ExpiresAt),
		secretKeyEmail:     []byte(req.Email),
		secretKeyFirstName: []byte(req.FirstName),
		secretKeyLastName:  []byte(req.LastName),
	}
	s := &corev1.Secret{
		ObjectMeta: metav1.ObjectMeta{
			Name: InviteSecretName, Namespace: ns,
			Labels:          map[string]string{labelManagedBy: managedBy, labelTenant: p.t.Name},
			OwnerReferences: []metav1.OwnerReference{ownerRef(p.t)},
		},
		Type: corev1.SecretTypeOpaque,
		Data: data,
	}
	err := p.r.Client.Create(ctx, s, client.FieldOwner(FieldOwner))
	if apierrors.IsAlreadyExists(err) {
		err = p.replaceSecretData(ctx, data)
	}
	if err != nil {
		return fmt.Errorf("storing the setup link in Secret %s: %w", p.secretID(), err)
	}
	logf.FromContext(ctx).Info("stored the admin invite Secret", "secret", InviteSecretName)
	return nil
}

func (p *pass) replaceSecretData(ctx context.Context, data map[string][]byte) error {
	existing, state, err := p.r.readInviteSecret(ctx, p.t)
	switch {
	case err != nil:
		return err
	case state == SecretForeign:
		return fmt.Errorf("it exists and is not controlled by this Tenant")
	case existing == nil:
		return fmt.Errorf("it was deleted while we wrote it")
	}
	next := existing.DeepCopy()
	next.Data = data
	if equality.Semantic.DeepEqual(existing.Data, next.Data) {
		return nil
	}
	return p.r.Client.Patch(ctx, next, client.MergeFromWithOptions(existing, client.MergeFromWithOptimisticLock{}), client.FieldOwner(FieldOwner))
}

// deleteSecret removes the invite Secret once nothing needs its token. A failure is retried; the
// Secret is harmless meanwhile.
func (p *pass) deleteSecret(ctx context.Context) error {
	if p.secret == nil {
		return nil
	}
	err := p.r.Client.Delete(ctx, p.secret, client.Preconditions{UID: &p.secret.UID})
	if client.IgnoreNotFound(err) != nil {
		return fmt.Errorf("deleting Secret %s: %w", p.secretID(), err)
	}
	logf.FromContext(ctx).Info("deleted the admin invite Secret", "secret", InviteSecretName)
	p.secret = nil
	return nil
}

func ownerRef(t *tlmv1alpha1.Tenant) metav1.OwnerReference {
	yes := true
	return metav1.OwnerReference{
		APIVersion: tlmv1alpha1.GroupVersion.String(), Kind: "Tenant", Name: t.Name, UID: t.UID,
		Controller: &yes, BlockOwnerDeletion: &yes,
	}
}

func retryOnConflict(fn func() error) error { return retry.RetryOnConflict(retry.DefaultRetry, fn) }

func statusEqual(a, b tlmv1alpha1.TenantStatus) bool { return equality.Semantic.DeepEqual(a, b) }
