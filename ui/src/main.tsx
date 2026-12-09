import { StrictMode } from 'react';
import { createRoot } from 'react-dom/client';
import { TooltipProvider, Toasty } from '@cloudflare/kumo';
import './styles/theme.css';
import App from './App';

createRoot(document.getElementById('root')!).render(
  <StrictMode>
    <TooltipProvider>
      <Toasty>
        <App />
      </Toasty>
    </TooltipProvider>
  </StrictMode>
);
